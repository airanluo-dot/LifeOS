import Foundation
import LifeAgent
import LifeCore
import Observation

struct ControlCommandRequest: Identifiable, Equatable {
    enum Action { case newAgent, newWorkflow, importFile }
    let id = UUID()
    let action: Action
}

extension Workspace {
    func openControl(_ action: ControlCommandRequest.Action) {
        guard canSwitch, session != nil else { return }
        changeDestination(.control)
        controlCommand = ControlCommandRequest(action: action)
    }
}

/// The execution host is shared by all windows on one physical copy. Navigation,
/// drafts, chosen inputs and sheets are window-local; delivery decisions are
/// single-use and any open window of the same copy can resolve one.
@MainActor
@Observable
final class ControlSession {
    let modelGateway: ModelGateway
    let scheduler: ControlScheduler
    let schedules: ControlSchedules
    let resources: ControlResources
    var store: ControlStore { scheduler.store }
    var library: Library { store.library }
    @ObservationIgnored private weak var owner: OpenLibrary?
    @ObservationIgnored private var windows = Set<UUID>()
    @ObservationIgnored private var visible = Set<UUID>()
    @ObservationIgnored private var polling: Task<Void, Never>?
    @ObservationIgnored private var jobs: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var firing: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var decisions = [UUID: CheckedContinuation<Bool, any Error>]()
    @ObservationIgnored private var stamp: Int64?
    @ObservationIgnored private var readNumber = 0
    @ObservationIgnored private var sleeping = false
    @ObservationIgnored private var lastTick = ContinuousClock.now
    @ObservationIgnored private var nextPage = 100
    private(set) var agents: [SavedAgent] = []
    private(set) var workflows: [SavedWorkflow] = []
    private(set) var runs: [SavedRun] = []
    private(set) var rules: [SavedSchedule] = []
    private(set) var imports: [Record] = []
    private(set) var hasEarlier = false
    private(set) var active = Set<UUID>()
    private(set) var armed = Set<UUID>()
    private(set) var deliveries = [DeliveryPreview]()
    private(set) var provisional = [UUID: [UUID: String]]()
    private(set) var reachable: Bool?
    private(set) var revision = 0
    var issue: String?

    init(library: Library, credentialScope: UUID? = nil) {
        let gateway = ModelGateway(credentialScope: credentialScope)
        self.modelGateway = gateway
        let scheduler = ControlScheduler(library: library, gateway: gateway)
        self.scheduler = scheduler
        self.schedules = ControlSchedules(scheduler: scheduler)
        self.resources = ControlResources(library: library, registry: scheduler.registry)
    }

    func attach(window id: UUID, to owner: OpenLibrary) {
        guard owner.store === library else { return }
        self.owner = owner
        windows.insert(id)
        guard polling == nil else { return }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                guard let delay = await self?.pulse() else { return }
                do { try await Task.sleep(for: delay) } catch { break }
            }
        }
    }

    func detach(window id: UUID) {
        windows.remove(id)
        visible.remove(id)
        guard windows.isEmpty else { return }
        polling?.cancel()
        polling = nil
        dismissAll()
        for task in jobs.values { task.cancel() }
        for task in firing.values { task.cancel() }
        Task {
            await schedules.disarmAll()
            await scheduler.stopAll(pause: true)
            armed = []
            active = []
        }
    }

    func show(window id: UUID) async {
        visible.insert(id)
        await refresh()
    }

    func hide(window id: UUID) {
        visible.remove(id)
    }

    func refresh() async {
        do { try await load() }
        catch is CancellationError {}
        catch { issue = controlMessage(error) }
    }

    private func load() async throws {
        readNumber &+= 1
        let read = readNumber
        let number = try await library.changeSequence()
        let host = scheduler.store
        let latest = try await host.runs(limit: min(nextPage + 1, 1_000))
        let definitions = try await host.agents(limit: 1_000)
        let graphs = try await host.workflows(limit: 1_000)
        let timers = try await host.schedules(limit: 1_000)
        let archives = try await library.list(kind: ControlKind.imported, limit: 1_000)
        let working = await scheduler.activeIDs
        let watching = await schedules.armedIDs
        try Task.checkCancellation()
        guard readNumber == read else { return }
        let recent = latest.prefix(nextPage)
        if runs.map(\.ref) != recent.map(\.ref) { runs = Array(recent) }
        hasEarlier = latest.count > nextPage
        if agents.map(\.ref) != definitions.map(\.ref) { agents = definitions }
        if workflows.map(\.ref) != graphs.map(\.ref) { workflows = graphs }
        if rules.map(\.ref) != timers.map(\.ref) { rules = timers }
        if imports.map(\.ref) != archives.map(\.ref) { imports = archives }
        if active != working { active = working }
        if armed != watching { armed = watching }
        stamp = number
        revision &+= 1
        try await resources.reload()
    }

    func earlier() async {
        nextPage = min(1_000, nextPage + 100)
        await refresh()
    }

    private func pulse() async -> Duration {
        guard !sleeping else { return .seconds(2) }
        if !armed.isEmpty && lastTick.duration(to: .now) >= .seconds(1) {
            lastTick = .now
            fire(networkRestored: false)
        }
        if !visible.isEmpty || !active.isEmpty || !jobs.isEmpty || !firing.isEmpty {
            do {
                let number = try await library.changeSequence()
                if stamp != number { try await load() }
            } catch is CancellationError {}
            catch { issue = controlMessage(error) }
        }
        return active.isEmpty && jobs.isEmpty && firing.isEmpty ? .seconds(1) : .milliseconds(300)
    }

    func changed() {
        stamp = nil
        owner?.changed()
    }

    func submit(_ ticket: ControlTicket, approval: ControlApproval) {
        let id = ticket.run.id
        guard !sleeping, jobs[id] == nil else { issue = controlMessage(ControlFailure.busy); return }
        active.insert(id)
        jobs[id] = Task { [weak self] in
            guard let self else { return }
            let updates = OrderedModelStream<StreamProgress> { [weak self] in self?.receive($0) }
            defer { updates.cancel() }
            do {
                _ = try await scheduler.start(ticket, approval: approval) { [weak self] proposal in
                    guard let self else { throw ControlFailure.revoked }
                    return try await self.decide(proposal)
                } stream: { update in updates.send(update) }
            } catch is CancellationError {}
            catch { issue = controlMessage(error) }
            dismiss(id)
            provisional[id] = nil
            jobs[id] = nil
            active.remove(id)
            changed()
            await refresh()
        }
    }

    private func receive(_ update: StreamProgress) {
        guard jobs[update.runID] != nil, !sleeping else { return }
        let text = (provisional[update.runID]?[update.nodeID] ?? "") + update.delta
        provisional[update.runID, default: [:]][update.nodeID] = String(text.suffix(8_192))
    }

    private func decide(_ proposal: DeliveryPreview) async throws -> Bool {
        let id = proposal.id
        guard !sleeping, jobs[proposal.runID] != nil, decisions[id] == nil else { throw ControlFailure.revoked }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { reply in
                decisions[id] = reply
                deliveries.append(proposal)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.drop(id) }
        }
    }

    func respond(to proposal: DeliveryPreview, send: Bool) {
        guard let original = deliveries.first(where: { $0.id == proposal.id }),
              original.fingerprint == proposal.fingerprint else { return }
        deliveries.removeAll { $0.id == proposal.id }
        decisions.removeValue(forKey: proposal.id)?.resume(returning: send && original.expires > .now)
    }

    private func drop(_ id: UUID) {
        deliveries.removeAll { $0.id == id }
        decisions.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    private func dismiss(_ run: UUID) {
        for id in deliveries.filter({ $0.runID == run }).map(\.id) { drop(id) }
    }

    private func dismissAll() {
        for id in Array(decisions.keys) { drop(id) }
        provisional = [:]
    }

    func stop(_ run: SavedRun, pause: Bool) async throws {
        let ids = await scheduler.activeIDs
        if ids.contains(run.id) {
            _ = try await scheduler.stop(run.id, pause: pause)
        } else if !pause {
            _ = try await scheduler.cancelInactive(run.ref)
        } else { throw ControlFailure.blocked }
        dismiss(run.id)
        changed()
        await refresh()
    }

    /// Session-wide suspension invalidates previews and in-flight calls.
    /// Timer arms are preserved across a sleep, but execution permits are not.
    func pauseAll() async {
        dismissAll()
        for task in jobs.values { task.cancel() }
        for task in firing.values { task.cancel() }
        await scheduler.stopAll(pause: true)
        active = []
        changed()
        if !visible.isEmpty { await refresh() }
    }

    func willSleep() async {
        guard !sleeping else { return }
        sleeping = true
        await pauseAll()
    }

    func didWake() async {
        guard sleeping else { return }
        sleeping = false
        fire(networkRestored: false)
        if !visible.isEmpty { await refresh() }
    }

    /// Reconnection queues only a previously armed event. Waiting requests,
    /// including those with uncertain results, are never silently resubmitted.
    func network(_ online: Bool) {
        let restored = reachable == false && online
        reachable = online
        if restored && !sleeping { fire(networkRestored: true) }
    }

    private func fire(networkRestored: Bool) {
        for id in armed where firing[id] == nil {
            if let rule = rules.first(where: { $0.id == id })?.value {
                if rule.trigger == .networkRestored && !networkRestored { continue }
                if let due = rule.trigger.nextMS, due > Int64(Date.now.timeIntervalSince1970 * 1_000) { continue }
            }
            firing[id] = Task { [weak self] in
                guard let self else { return }
                defer { firing[id] = nil }
                do {
                    let result = try await schedules.tick(id, networkRestored: networkRestored)
                    if result != nil { changed() }
                    if result != nil || !visible.isEmpty { await refresh() }
                } catch is CancellationError {}
                catch {
                    issue = controlMessage(error)
                    await refresh()
                }
                armed = await schedules.armedIDs
            }
        }
    }
}
