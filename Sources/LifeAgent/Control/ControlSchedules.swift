import Foundation
import LifeCore

/// UTC instants. Recurrence is an elapsed duration independent of a display
/// time zone. A coalesced tick advances across the entire missed interval.
public enum ControlTrigger: Codable, Equatable, Sendable {
    public enum Missed: String, Codable, Sendable { case skip, coalesce }
    case once(atMS: Int64)
    case interval(nextMS: Int64, periodMS: Int64, missed: Missed)
    case editedSources
    case networkRestored

    public var nextMS: Int64? {
        switch self {
        case .once(let due), .interval(let due, _, _): due
        case .editedSources, .networkRestored: nil
        }
    }

    func validate() throws {
        if let due = nextMS, !(0...Int64.max / 4).contains(due) { throw ControlFailure.invalidDefinition }
        if case .interval(_, let period, _) = self, !(1_000...31_622_400_000).contains(period) {
            throw ControlFailure.invalidDefinition
        }
    }
}

public struct ControlSchedule: Identifiable, Codable, Equatable, Sendable {
    public let version: Int
    public let id: UUID
    public let name: String
    public let workflow: Reference
    public internal(set) var inputs: [Reference]
    public internal(set) var trigger: ControlTrigger
    public internal(set) var lastRun: Reference?
    public internal(set) var enabled: Bool
    public internal(set) var skipped: Int64
    public internal(set) var issued: Int64

    public init(id: UUID = UUID(), name: String, workflow: Reference, inputs: [Reference], trigger: ControlTrigger) {
        self.version = 1
        self.id = id
        self.name = name
        self.workflow = workflow
        self.inputs = inputs
        self.trigger = trigger
        self.lastRun = nil
        self.enabled = true
        self.skipped = 0
        self.issued = 0
    }

    var links: [Reference] { [workflow] + inputs + [lastRun].compactMap { $0 } }

    func validate(library: UUID) throws {
        guard version == 1, validTitle(name), validPins(inputs, library: library),
              workflow.library == library, workflow.revision != nil, workflow.fragment == nil,
              (0...Int64.max / 4).contains(issued), (0...Int64.max / 4).contains(skipped),
              lastRun.map({ $0.library == library && $0.fragment == nil && $0.revision != nil }) ?? true,
              (lastRun == nil) == (issued == 0),
              trigger != .editedSources || (!inputs.isEmpty && inputs.allSatisfy({ $0.fragment == nil }))
        else { throw ControlFailure.invalidDefinition }
        try trigger.validate()
    }

    func content() throws -> Content {
        let text: String
        switch trigger {
        case .once(let instant): text = "once \(instant)"
        case .interval(let next, let period, let missed): text = "interval \(next) +\(period) \(missed.rawValue)"
        case .editedSources: text = "editedSources"
        case .networkRestored: text = "networkRestored"
        }
        return Content(title: name, text: text, links: links,
                       fields: ["control": "1", "enabled": String(enabled), "issued": String(issued),
                                "skipped": String(skipped)], payload: try controlData(self))
    }
}

public typealias SavedSchedule = SavedDefinition<ControlSchedule>

extension ControlStore {
    func decodeSchedule(_ record: Record) throws -> SavedSchedule {
        let value = try record.controlValue(ControlSchedule.self, kind: ControlKind.schedule)
        try value.validate(library: library.id)
        guard value.id == record.id, value.links == record.content.links else { throw ControlFailure.invalidDefinition }
        return SavedDefinition(record, value)
    }

    public func schedule(_ ref: Reference) async throws -> SavedSchedule {
        try await decodeSchedule(library.read(ref))
    }

    public func schedules(limit: Int = 100, offset: Int = 0) async throws -> [SavedSchedule] {
        try await library.list(kind: ControlKind.schedule, limit: limit, offset: offset).map(decodeSchedule)
    }
}

/// A grant for a finite number of identical local executions of the precise
/// approved graph. Cannot be serialized, rearmed after restart, or applied to
/// events involving different source text or a network service.
public struct LocalSchedulePreview: Identifiable, Sendable {
    public let id: UUID
    public let schedule: SavedSchedule
    public let workflow: SavedWorkflow
    public let agents: [SavedAgent]
    public let tools: [ToolDefinition]
    public let requiredTools: Set<ToolGrant>
    public let offeredTools: Set<ToolGrant>
    public let excerpts: [Excerpt]
    public let assignments: [UUID: [Reference]]
    public let recovered: Bool
    public let expires: Date
    fileprivate let owner: UUID
    fileprivate let catalog: Reference?
    public var catalogRevision: Reference? { tools.isEmpty ? nil : catalog }
    fileprivate let deadline: ContinuousClock.Instant
    fileprivate let wake: ControlWakeGuard

    /// A host can invalidate this preview and its automatic grant directly
    /// from a power notification, before an asynchronous actor hop.
    public func interruptForSleep() { wake.interrupt() }
}

public struct LocalScheduleStatus: Sendable, Equatable {
    public let remaining: Int
    public let expires: Date
}

public actor ControlSchedules {
    private var owner = UUID()
    private let scheduler: ControlScheduler
    public nonisolated let store: ControlStore

    private struct LocalGrant: Sendable {
        let preview: LocalSchedulePreview
        let approval: ControlApproval
        var remaining: Int
        let expires: Date
    }
    private struct Active: Sendable {
        var base: Reference
        let permit: ReviewPermit
        var local: LocalGrant?
    }
    private var active = [UUID: Active]()
    private var busy = Set<UUID>()
    private var driving = [UUID: Task<SavedRun, any Error>]()
    private var generation = UUID()
    private var used = Set<UUID>()
    public var armedIDs: Set<UUID> { Set(active.keys) }
    public var automatic: [UUID: LocalScheduleStatus] {
        active.compactMapValues { entry in
            entry.local.map { LocalScheduleStatus(remaining: $0.remaining, expires: $0.expires) }
        }
    }

    public init(scheduler: ControlScheduler) {
        self.scheduler = scheduler
        self.store = scheduler.store
    }

    private func plan(for rule: ControlSchedule) async throws -> ControlPlan {
        try await ControlPlan.make(store: store, registry: scheduler.registry, workflow: rule.workflow, inputs: rule.inputs)
    }

    private func review(_ base: Reference) async throws -> SavedSchedule {
        let saved = try await store.schedule(base.latest)
        guard saved.ref == base, saved.value.enabled else { throw ControlFailure.stalePreview }
        return saved
    }

    /// Registration grants no authority, even if a document was restored or imported.
    @discardableResult
    public func register(_ rule: ControlSchedule) async throws -> SavedSchedule {
        try rule.validate(library: store.library.id)
        guard rule.enabled, rule.issued == 0, rule.skipped == 0 else { throw ControlFailure.invalidDefinition }
        let plan = try await plan(for: rule)
        if rule.trigger == .editedSources { _ = try await edited(rule.inputs) }
        let record = try await store.library.commit([
            .create(id: rule.id, kind: ControlKind.schedule, space: .restricted, content: try rule.content())
        ], reason: "control.scheduleCreated", constraints: plan.constraints)[0]
        return SavedDefinition(record, rule)
    }

    public func arm(_ base: Reference) async throws {
        let current = generation
        let saved = try await review(base)
        _ = try await plan(for: saved.value)
        guard current == generation, active[saved.id] == nil, !busy.contains(saved.id), active.count < 128 else {
            throw ControlFailure.busy
        }
        active[saved.id] = Active(base: base, permit: ReviewPermit(expires: .distantFuture))
    }

    public func localPreview(_ base: Reference) async throws -> LocalSchedulePreview {
        let wake = ControlWakeGuard()
        let initial = owner
        let saved = try await review(base)
        let plan = try await plan(for: saved.value)
        guard saved.value.trigger.nextMS != nil, !plan.agents.contains(where: { $0.value.profile.usesNetwork })
        else { throw ControlFailure.invalidScope }
        let excerpts = try await store.library.projected(ScopedSelection(plan.fixed, spaces: ControlPlan.spaces))
        guard initial == owner, wake.valid else { throw ControlFailure.revoked }
        return LocalSchedulePreview(id: UUID(), schedule: saved, workflow: plan.workflow, agents: plan.agents,
                                    tools: plan.tools, requiredTools: plan.required, offeredTools: plan.offered,
                                    excerpts: excerpts, assignments: plan.assignments, recovered: store.library.isRecovered,
                                    expires: Date.now.addingTimeInterval(600), owner: owner, catalog: plan.catalog,
                                    deadline: .now.advanced(by: .seconds(600)), wake: wake)
    }

    /// One day's host-session ceiling. Each invocation still enforces its own
    /// byte, token and monetary limits. Human gates always interrupt.
    public func armLocal(_ preview: LocalSchedulePreview, approval: ControlApproval,
                         repetitions: Int, validFor: TimeInterval) async throws {
        let current = generation
        let id = preview.schedule.id
        guard preview.owner == owner, (1...100).contains(repetitions), (1...86_400).contains(validFor),
              approval.read, approval.write, !approval.loopback, !approval.requestRemoteApproval,
              approval.gate == nil, !preview.recovered || approval.confirmedRecovery,
              approval.tools.isSubset(of: preview.offeredTools), preview.requiredTools.isSubset(of: approval.tools)
        else { throw ControlFailure.approvalRequired }
        let fresh = try await localPreview(preview.schedule.ref)
        guard preview.wake.valid else { throw ControlFailure.revoked }
        guard generation == current, preview.expires > .now, preview.deadline > .now,
              preview.catalog == fresh.catalog, fresh.tools == preview.tools, fresh.excerpts == preview.excerpts,
              !busy.contains(id), active[id] == nil, active.count < 128, used.insert(preview.id).inserted
        else { throw ControlFailure.stalePreview }
        let expires = Date.now.addingTimeInterval(validFor)
        let permit = ReviewPermit(expires: expires, wake: preview.wake)
        active[id] = Active(base: preview.schedule.ref, permit: permit, local: LocalGrant(
            preview: preview, approval: approval, remaining: repetitions, expires: expires))
    }

    public func disarm(_ id: UUID) {
        generation = UUID()
        active.removeValue(forKey: id)?.permit.revoke()
        driving[id]?.cancel()
    }

    /// Sleep or session-wide pause invalidates all automatic approvals and
    /// open approval sheets. Watching can still queue an owner-reviewed run.
    public func suspendAutomatic() {
        generation = UUID()
        owner = UUID()
        used.removeAll()
        for (id, entry) in active where entry.local != nil {
            entry.permit.revoke()
            driving[id]?.cancel()
            active[id] = Active(base: entry.base, permit: ReviewPermit(expires: .distantFuture))
        }
    }

    public func disarmAll() {
        owner = UUID()
        used.removeAll()
        generation = UUID()
        for id in Array(active.keys) { disarm(id) }
        for task in driving.values { task.cancel() }
    }

    @discardableResult
    public func retire(_ base: Reference) async throws -> SavedSchedule {
        let saved = try await review(base)
        disarm(saved.id)
        var rule = saved.value
        rule.enabled = false
        let record = try await store.library.commit([.revise(base: base, content: try rule.content())],
                                                     reason: "control.scheduleDisabled")[0]
        return SavedDefinition(record, rule)
    }

    private func edited(_ pins: [Reference]) async throws -> [Reference] {
        var new = [Reference]()
        for pin in pins {
            let item = try await store.library.latest(pin)
            guard pin.fragment == nil, item.author == "user", !item.kind.hasPrefix("org.lifeos.control."),
                  !["run", "review", "approval", "artifact", "relation", "task", "taskDefinition", "folder"].contains(item.kind)
            else { throw ControlFailure.invalidScope }
            new.append(item.ref)
        }
        return new
    }

    /// Run on timer, workspace change, wake and offline → online transitions.
    /// Competing windows race a single compare-and-swap and cannot duplicate a cursor.
    @discardableResult
    public func tick(_ id: UUID, atMS now: Int64 = Int64(Date.now.timeIntervalSince1970 * 1_000),
                     networkRestored: Bool = false) async throws -> SavedRun? {
        guard var session = active[id], busy.insert(id).inserted else { return nil }
        defer { busy.remove(id) }
        guard (0...Int64.max / 4).contains(now) else { throw ControlFailure.invalidDefinition }
        let permit = session.permit
        do {
            try permit.check()
            let saved = try await review(session.base)
            var rule = saved.value
            if let due = rule.trigger.nextMS, now < due { return nil }
            if rule.trigger == .networkRestored && !networkRestored { return nil }
            if let prior = rule.lastRun {
                let last = try await store.run(prior.object)
                guard last.value.state == .completed || last.value.state == .cancelled else { return nil }
            }
            var issue = true
            switch rule.trigger {
            case .once: rule.enabled = false
            case .interval(let due, let period, let policy):
                let elapsed = (now - due) / period + 1
                rule.trigger = .interval(nextMS: due + elapsed * period, periodMS: period, missed: policy)
                issue = elapsed == 1 || policy == .coalesce
                rule.skipped += elapsed - (issue ? 1 : 0)
            case .editedSources:
                let updates = try await edited(rule.inputs)
                guard updates != rule.inputs else { return nil }
                rule.inputs = updates
            case .networkRestored: break
            }
            try permit.check()
            let plan = try await plan(for: rule)
            if let grant = session.local {
                guard grant.remaining > 0, grant.preview.catalog == plan.catalog,
                      grant.preview.tools == plan.tools, grant.preview.workflow.ref == plan.workflow.ref,
                      grant.preview.schedule.value.inputs == rule.inputs
                else { throw ControlFailure.stalePreview }
            }
            var changes = [Change]()
            if issue {
                let run = WorkflowRun(id: UUID(), workflow: plan.workflow, inputs: rule.inputs, schedule: saved.ref)
                let rev = UUID()
                rule.lastRun = Reference(library: store.library.id, object: run.id, revision: rev)
                rule.issued += 1
                changes.append(.insert(id: run.id, revision: rev, kind: ControlKind.run, space: .restricted,
                                       content: try run.content()))
            }
            try rule.validate(library: store.library.id)
            changes.append(.revise(base: saved.ref, content: try rule.content()))
            let constraints = plan.constraints
            let guards = CommitConstraints(current: constraints.current + (rule.trigger == .editedSources ? rule.inputs : []),
                                           selections: constraints.selections, absent: constraints.absent)
            let records = try await store.library.commit(changes, reason: issue ? "control.triggered" : "control.missed",
                                                         constraints: guards, beforeCommit: { try permit.check() })
            guard let advanced = records.last, active[id]?.permit === permit else { throw ControlFailure.revoked }
            session.base = advanced.ref
            active[id] = session
            guard issue else { return nil }
            let run = try store.decodeRun(records[0])
            guard var local = session.local else {
                if !rule.enabled { active[id] = nil }
                return run
            }
            let ticket = try await scheduler.preview(run.ref)
            try permit.check()
            guard active[id]?.permit === permit, ticket.excerpts == local.preview.excerpts,
                  ticket.tools == local.preview.tools else {
                await scheduler.discard(ticket)
                throw ControlFailure.stalePreview
            }
            local.remaining -= 1
            session.local = local
            active[id] = session
            let approval = local.approval
            let task = Task { [scheduler] in
                try await scheduler.startApproved(ticket, approval: approval, parent: permit)
            }
            driving[id] = task
            defer { driving[id] = nil }
            let outcome = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            if !rule.enabled || local.remaining == 0 || outcome.value.state != .completed {
                if active[id]?.permit === permit { active[id] = nil }
            }
            return outcome
        } catch {
            if active[id]?.permit === permit { disarm(id) }
            if error as? ReviewError == .expired { throw ControlFailure.expired }
            if error as? ReviewError == .revoked { throw ControlFailure.revoked }
            throw error
        }
    }
}
