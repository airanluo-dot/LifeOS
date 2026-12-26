import Foundation
import LifeCore
import Synchronization

/// Intervals are UTC instants and elapsed milliseconds. Calendar recurrence rules are not implied.
public enum ReviewTrigger: Codable, Sendable, Equatable {
    public enum Missed: String, Codable, Sendable { case skip, coalesce }
    case interval(nextMS: Int64, periodMS: Int64, missed: Missed)
    case editedSources
}

/// One explicitly armed, foreground schedule. A trigger can only create a pending approval.
/// The host calls poll on wake, on a timer, or after the library's change notification.
/// Neither the activation nor the authority to perform a review survives restoration.
public actor ReviewSchedule {
    private final class Activation: Sendable {
        let id: UUID
        private let active = Mutex<Bool>(true)
        init(id: UUID) { self.id = id }
        func close() { active.withLock { $0 = false } }
        func check() throws {
            guard active.withLock({ $0 }) else { throw ReviewError.revoked }
        }
    }

    private static let task = "lifeos.review-trigger.v1"
    private let library: Library
    private let engine: ReviewEngine
    private let modelName: String
    private let ceiling: Int
    private var activation: Activation?
    private var armedRevision: Reference?
    private var generation = UUID()
    private var pending: ReviewTicket?
    private var polling = false
    private var executing = false

    public init(library: Library, model: (any LocalReviewModel)? = nil) {
        self.library = library
        self.engine = ReviewEngine(library: library, model: model)
        self.modelName = model?.name ?? "LifeOS · Source comparison"
        self.ceiling = min(model?.maxInputBytes ?? 131_072, 131_072)
    }

    /// The returned definition is inert. A fresh call to arm is required in each host session.
    public func register(inputs: [Reference], trigger: ReviewTrigger, maxBytes: Int) async throws -> Record {
        try validate(inputs, trigger: trigger, budget: maxBytes)
        let content = Content(
            title: Locale.preferredLanguages.first?.hasPrefix("zh") == true ? "复核提醒" : "Review reminder",
            links: inputs,
            fields: ["task": Self.task, "model": modelName, "maxBytes": String(maxBytes), "send": "denied"],
            payload: try JSONEncoder().encode(trigger))
        let created = try await library.commit(
            [.create(kind: "taskDefinition", space: .restricted, content: content)],
            reason: "schedule.registered", validating: inputs)
        guard let rule = created.first else { throw ReviewError.persistence }
        return rule
    }

    /// A stale caller must preview the latest definition before arming it.
    public func arm(_ base: Reference) async throws {
        guard !polling, !executing, activation == nil else { throw ReviewError.busy }
        polling = true
        defer { polling = false }
        let attempt = generation
        let current = try await library.latest(base)
        guard current.ref == base else { throw ReviewError.approvalRequired }
        _ = try decode(current)
        try await checkPriorRun(current)
        guard attempt == generation, !Task.isCancelled else { throw ReviewError.revoked }
        activation = Activation(id: current.id)
        armedRevision = current.ref
    }

    public func disarm() async throws {
        generation = UUID()
        activation?.close()
        activation = nil
        armedRevision = nil
        if let ticket = pending {
            pending = nil
            do { try await engine.revoke(ticket.id) }
            catch ReviewError.alreadyFinished { /* The committed draft remains visible. */ }
        }
    }

    /// Cursor advance and approval creation share one optimistic transaction. A competing
    /// window may observe the same event but cannot create a second run for the same cursor.
    public func poll(atMS now: Int64 = Int64(Date.now.timeIntervalSince1970 * 1000)) async throws -> ReviewTicket? {
        guard let current = activation else { return nil }
        guard !polling, !executing else { return nil }
        guard (0...Int64.max / 4).contains(now) else { throw ReviewError.invalidScope }
        polling = true
        defer { polling = false }
        if let waiting = pending {
            guard waiting.expires <= .now else { return nil }
            pending = nil
            try await engine.revoke(waiting.id)
        }
        let base = try await library.read(Reference(library: library.id, object: current.id))
        guard armedRevision == base.ref else { throw ReviewError.approvalRequired }
        let (trigger, budget) = try decode(base)
        try await checkPriorRun(base)
        var next = base.content
        switch trigger {
        case .interval(let due, let period, let missed):
            guard now >= due else { return nil }
            let count = (now - due) / period + 1
            let cursor = due + count * period
            next.payload = try JSONEncoder().encode(ReviewTrigger.interval(nextMS: cursor, periodMS: period, missed: missed))
            next.fields["elapsedIntervals"] = String(count)
            if missed == .skip && count > 1 {
                let skipped = try await library.commit(
                    [.revise(base: base.ref, content: next)], reason: "schedule.skipped",
                    beforeCommit: { try current.check() })
                if activation === current { armedRevision = skipped.first?.ref }
                return nil
            }
        case .editedSources:
            var proposed = [Reference]()
            for ref in base.content.links {
                try current.check()
                let item = try await library.latest(ref)
                // Only owner edits to the watched source itself can trigger a review.
                // A run, an output and a new grant cannot trigger each other.
                guard item.author == "user",
                      !["taskDefinition", "task", "run", "approval", "artifact", "review", "relation"].contains(item.kind)
                else { throw ReviewError.inaccessible }
                proposed.append(item.ref)
            }
            guard proposed != base.content.links else { return nil }
            next.links = proposed
        }
        try current.check()
        let update = ReviewEngine.ScheduleAdvance(base: base.ref, next: next, check: { try current.check() })
        let request = try await engine.prepare(inputs: next.links, maxBytes: budget, validFor: 600, schedule: update)
        do {
            let advanced = try await library.latest(base.ref)
            try current.check()
            guard advanced.previous == base.revision,
                  advanced.content.fields["lastRunID"] == request.id.uuidString else {
                throw ReviewError.approvalRequired
            }
            armedRevision = advanced.ref
        } catch {
            try await Task { try await self.engine.revoke(request.id) }.value
            throw error
        }
        pending = request
        return request
    }

    public func approve(_ request: ReviewTicket, read: Bool, draft: Bool, send: Bool) async throws -> ReviewOutcome {
        guard activation != nil, pending == request, !executing else { throw ReviewError.approvalRequired }
        executing = true
        defer { pending = nil; executing = false }
        return try await engine.approve(request, read: read, draft: draft, send: send)
    }

    private func decode(_ rule: Record) throws -> (ReviewTrigger, Int) {
        guard rule.kind == "taskDefinition", rule.space == .restricted, rule.content.fields["task"] == Self.task,
              rule.content.fields["model"] == modelName, rule.content.fields["send"] == "denied",
              rule.content.fields["deleted"] != "true", let data = rule.content.payload,
              let budget = Int(rule.content.fields["maxBytes"] ?? "") else { throw ReviewError.invalidScope }
        let trigger = try JSONDecoder().decode(ReviewTrigger.self, from: data)
        try validate(rule.content.links, trigger: trigger, budget: budget)
        return (trigger, budget)
    }

    private func validate(_ refs: [Reference], trigger: ReviewTrigger, budget: Int) throws {
        guard (1...64).contains(refs.count), Set(refs).count == refs.count,
              refs.allSatisfy({ $0.revision != nil && $0.library == library.id }) else { throw ReviewError.invalidScope }
        guard budget > 0 && budget <= ceiling else { throw ReviewError.overBudget }
        switch trigger {
        case .interval(let next, let period, _):
            guard (0...Int64.max / 4).contains(next), (1...Int64.max / 4).contains(period)
            else { throw ReviewError.invalidScope }
        case .editedSources:
            // No implicit reinterpretation of a fragment or copying of a whole parent.
            guard refs.allSatisfy({ $0.fragment == nil }), Set(refs.map(\.object)).count == refs.count
            else { throw ReviewError.invalidScope }
        }
    }

    private func checkPriorRun(_ rule: Record) async throws {
        guard let value = rule.content.fields["lastRunID"] else { return }
        guard let id = UUID(uuidString: value) else { throw ReviewError.invalidScope }
        let previous = try await library.read(Reference(library: library.id, object: id))
        guard previous.kind == "run", previous.content.fields["scheduleID"] == rule.id.uuidString,
              let state = RunState(rawValue: previous.content.fields["state"] ?? "") else {
            throw ReviewError.invalidScope
        }
        guard state.isTerminal || state == .paused else { throw ReviewError.busy }
    }
}
