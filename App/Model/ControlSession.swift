import Foundation
import LifeAgent
import LifeCore
import Observation
#if os(macOS)
import Network
#endif

/// Text shown while a model call is running. A node may invoke more than one
/// model call (e.g. after a tool reply). Never concatenate those rounds.
struct ProvisionalModelText {
    private(set) var text = ""
    private var call: UUID?
    private var retired = Set<UUID>()

    mutating func receive(callID: UUID, delta: String) {
        guard !retired.contains(callID) else { return }
        if call != callID {
            if let call { retired.insert(call) }
            call = callID
            text = ""
        }
        text = String((text + delta).suffix(8_192))
    }
}

struct ControlCommandRequest: Identifiable, Equatable {
    enum Action: Equatable {
        case newAgent, newWorkflow, importFile
        case record(Reference)
        case origin(UUID, output: Reference)
    }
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
    @ObservationIgnored private var drain: Task<Void, Never>?
    @ObservationIgnored private var pendingRestoration = false
    private var sleeping = false
    private var closing = false
    private var lastWindowClosed = false
    private var draining = false
    private(set) var permissionEpoch = UUID()
    var suspended: Bool { sleeping || closing || lastWindowClosed || draining }
    @ObservationIgnored private var lastTick = ContinuousClock.now
    @ObservationIgnored private var nextPage = 100
    @ObservationIgnored private var linkedRuns = Set<UUID>()
    private(set) var agents: [SavedAgent] = []
    private(set) var workflows: [SavedWorkflow] = []
    private(set) var runs: [SavedRun] = []
    private(set) var rules: [SavedSchedule] = []
    private(set) var imports: [Record] = []
    private(set) var hasEarlier = false
    private(set) var active = Set<UUID>()
    private(set) var armed = Set<UUID>()
    private(set) var automatic = [UUID: LocalScheduleStatus]()
    #if os(macOS)
    @ObservationIgnored private var monitor: NWPathMonitor?
    @ObservationIgnored private var connectionID = UUID()
    #endif
    private(set) var deliveries = [DeliveryPreview]()
    private(set) var provisional = [UUID: [UUID: ProvisionalModelText]]()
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
        guard !closing, owner.store === library else { return }
        lastWindowClosed = false
        self.owner = owner
        windows.insert(id)
        guard polling == nil else { return }
        #if os(macOS)
        // One ordered stream of network events per physical copy, regardless
        // of how many windows are attached.
        let path = NWPathMonitor()
        let token = UUID()
        connectionID = token
        path.pathUpdateHandler = { [weak self] state in
            let online = state.status == .satisfied
            Task { @MainActor in
                guard let self, self.connectionID == token, self.monitor != nil else { return }
                self.network(online)
            }
        }
        monitor = path
        path.start(queue: DispatchQueue(label: "org.lifeos.connectivity"))
        #endif
        polling = Task { [weak self] in
            while !Task.isCancelled {
                guard let delay = await self?.pulse() else { return }
                do { try await Task.sleep(for: delay) } catch { break }
            }
        }
    }

    func detach(window id: UUID) {
        guard windows.remove(id) != nil else { return }
        visible.remove(id)
        guard windows.isEmpty else { return }
        lastWindowClosed = true
        sleeping = false
        stopObserving()
        _ = invalidate(.lastWindow)
    }

    private func stopObserving() {
        polling?.cancel()
        polling = nil
        #if os(macOS)
        monitor?.cancel()
        monitor = nil
        connectionID = UUID()
        #endif
        reachable = nil
        pendingRestoration = false
    }

    private enum Interruption { case pause, lastWindow, terminate }

    /// A new window may open immediately after the last one closes. Do not let
    /// a delayed stop from the old window race a newly approved operation.
    private func invalidate(_ reason: Interruption) -> Task<Void, Never> {
        let prior = drain
        let epoch = UUID()
        permissionEpoch = epoch
        draining = true
        readNumber &+= 1
        stamp = nil
        automatic = [:]
        if reason != .pause { armed = [] }
        resources.suspend()
        dismissAll()
        let operations = Array(jobs.values) + Array(firing.values)
        for task in operations { task.cancel() }
        let task = Task { @MainActor in
            await prior?.value
            if reason == .pause { await schedules.suspendAutomatic() }
            else { await schedules.disarmAll() }
            if reason == .terminate { await scheduler.shutdown() }
            else { await scheduler.stopAll(pause: true) }
            for operation in operations { await operation.value }
            guard permissionEpoch == epoch else { return }
            active = []
            automatic = [:]
            if reason != .pause { armed = [] }
            draining = false
            drain = nil
            changed()
        }
        drain = task
        return task
    }

    func shutdown() async {
        guard !closing else { await drain?.value; return }
        closing = true
        windows.removeAll()
        visible.removeAll()
        stopObserving()
        await invalidate(.terminate).value
    }

    func show(window id: UUID) async {
        visible.insert(id)
        await drain?.value
        guard visible.contains(id), !suspended else { return }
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
        let latest = try await Self.pages(maximum: nextPage + 1) { try await host.runs(limit: $0, offset: $1) }
        let definitions = try await Self.pages { try await host.agents(limit: $0, offset: $1) }
        let graphs = try await Self.pages { try await host.workflows(limit: $0, offset: $1) }
        let timers = try await Self.pages { try await host.schedules(limit: $0, offset: $1) }
        let archives = try await Self.pages { try await host.library.list(kind: ControlKind.imported, limit: $0, offset: $1) }
        var recent = Array(latest.prefix(nextPage))
        let shown = Set(recent.map(\.id))
        for id in linkedRuns.subtracting(shown) {
            if let run = try? await host.run(id) { recent.append(run) }
        }
        let working = await scheduler.activeIDs
        let watching = await schedules.armedIDs
        let grants = await schedules.automatic
        try Task.checkCancellation()
        guard readNumber == read else { return }
        if runs.map(\.ref) != recent.map(\.ref) { runs = recent }
        hasEarlier = latest.count > nextPage
        if agents.map(\.ref) != definitions.map(\.ref) { agents = definitions }
        if workflows.map(\.ref) != graphs.map(\.ref) { workflows = graphs }
        if rules.map(\.ref) != timers.map(\.ref) { rules = timers }
        if imports.map(\.ref) != archives.map(\.ref) { imports = archives }
        if active != working { active = working }
        if armed != watching { armed = watching }
        if automatic != grants { automatic = grants }
        stamp = number
        revision &+= 1
        try await resources.reload()
    }

    /// Library.list is bounded per page. Keep the full definition catalog
    /// selectable and grow run history on demand without a 1,000-run ceiling.
    nonisolated private static func pages<Row: Identifiable & Sendable>(
        maximum: Int = .max, fetch: @Sendable (Int, Int) async throws -> [Row]
    ) async throws -> [Row] where Row.ID == UUID {
        var result = [Row](), seen = Set<UUID>(), offset = 0
        while offset < maximum {
            try Task.checkCancellation()
            let count = min(500, maximum - offset)
            let page = try await fetch(count, offset)
            result.append(contentsOf: page.filter { seen.insert($0.id).inserted })
            if page.count < count { break }
            offset += count
        }
        return result
    }

    func earlier() async {
        nextPage += 100
        await refresh()
    }

    /// A link from a report or a schedule can point beyond loaded history.
    /// Never substitute the first visible run when following such a link.
    func includeRun(_ id: UUID, output: Reference? = nil, version: Reference? = nil) async throws {
        let saved = try await store.run(id)
        guard output.map(saved.value.outputs.contains) ?? true,
              version.map({ saved.ref == $0 }) ?? true else { throw ControlFailure.stalePreview }
        readNumber &+= 1
        linkedRuns.insert(id)
        if let index = runs.firstIndex(where: { $0.id == id }) { runs[index] = saved }
        else { runs.append(saved) }
    }

    private func pulse() async -> Duration {
        guard !suspended else { return .seconds(1) }
        if pendingRestoration { fire(networkRestored: true) }
        if !armed.isEmpty && lastTick.duration(to: .now) >= .seconds(1) {
            lastTick = .now
            if automatic.values.contains(where: { $0.expires <= Date.now }) {
                for id in automatic.compactMap({ $0.value.expires <= Date.now ? $0.key : nil }) {
                    await schedules.disarm(id)
                }
                armed = await schedules.armedIDs
                automatic = await schedules.automatic
            }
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
        guard !suspended, jobs[id] == nil else {
            issue = controlMessage(ControlFailure.busy)
            Task { await scheduler.discard(ticket) }
            return
        }
        active.insert(id)
        jobs[id] = Task { [weak self] in
            guard let self else { return }
            let updates = OrderedModelStream<StreamProgress> { [weak self] in self?.receive($0) }
            do {
                _ = try await scheduler.start(ticket, approval: approval) { [weak self] proposal in
                    guard let self else { throw ControlFailure.revoked }
                    return try await self.decide(proposal)
                } stream: { update in updates.send(update) }
            } catch is CancellationError {}
            catch { issue = controlMessage(error) }
            updates.cancel()
            dismiss(id)
            provisional[id] = nil
            jobs[id] = nil
            active.remove(id)
            changed()
            await refresh()
        }
    }

    private func receive(_ update: StreamProgress) {
        guard jobs[update.runID] != nil, !suspended else { return }
        provisional[update.runID, default: [:]][update.nodeID, default: ProvisionalModelText()]
            .receive(callID: update.callID, delta: update.delta)
    }

    private func decide(_ proposal: DeliveryPreview) async throws -> Bool {
        let id = proposal.id
        guard !suspended, jobs[proposal.runID] != nil, decisions[id] == nil else { throw ControlFailure.revoked }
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
    /// Timers may queue requests after a sleep. Automatic execution requires a new review.
    func pauseAll() async {
        guard !closing, !lastWindowClosed else { return }
        await invalidate(.pause).value
        if !suspended && !visible.isEmpty { await refresh() }
    }

    func willSleep() async {
        guard !sleeping, !closing, !lastWindowClosed else { return }
        sleeping = true
        await pauseAll()
    }

    func didWake() async {
        guard sleeping else { return }
        sleeping = false
        await drain?.value
        guard !suspended else { return }
        fire(networkRestored: pendingRestoration)
        if !visible.isEmpty { await refresh() }
    }

    /// Reconnection queues only a previously armed event. Waiting requests,
    /// including those with uncertain results, are never silently resubmitted.
    func network(_ online: Bool) {
        guard !closing, !lastWindowClosed else { return }
        if !online { pendingRestoration = false }
        else if reachable == false { pendingRestoration = true }
        reachable = online
        if pendingRestoration && !suspended { fire(networkRestored: true) }
    }

    private func fire(networkRestored: Bool) {
        guard !suspended, !Task.isCancelled else { return }
        if networkRestored { pendingRestoration = false }
        for id in armed where firing[id] == nil {
            if let rule = rules.first(where: { $0.id == id })?.value {
                if rule.trigger == .networkRestored && !networkRestored { continue }
                if let due = rule.trigger.nextMS, due > Int64(Date.now.timeIntervalSince1970 * 1_000) { continue }
            }
            firing[id] = Task { [weak self] in
                guard let self else { return }
                defer { firing[id] = nil }
                guard !suspended, !Task.isCancelled else { return }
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
