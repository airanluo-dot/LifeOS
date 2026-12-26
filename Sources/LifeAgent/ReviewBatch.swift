import Foundation
import LifeCore

/// One worker's immutable ceiling for this host session. Dependencies grant no additional access.
public struct ReviewWorker: Sendable, Identifiable {
    public let id: UUID
    public let role: String
    public let allowed: Set<Reference>
    public let concurrentLimit: Int
    fileprivate let model: (any LocalReviewModel)?

    public init(id: UUID, role: String, allowed: Set<Reference>,
                concurrentLimit: Int = 1, model: (any LocalReviewModel)? = nil) {
        self.id = id
        self.role = role
        self.allowed = allowed
        self.concurrentLimit = concurrentLimit
        self.model = model
    }
}

public struct ReviewStep: Sendable, Codable, Equatable, Identifiable {
    public let id: UUID
    public let workerID: UUID
    public let inputs: [Reference]
    public let after: [UUID]
    public let maxBytes: Int

    public init(id: UUID = UUID(), workerID: UUID, inputs: [Reference], after: [UUID] = [], maxBytes: Int) {
        self.id = id
        self.workerID = workerID
        self.inputs = inputs
        self.after = after
        self.maxBytes = maxBytes
    }
}

public struct StepProgress: Codable, Sendable, Equatable {
    public let step: ReviewStep
    public let role: String
    public let model: String
    public fileprivate(set) var state: RunState
    public fileprivate(set) var run: Reference
    public fileprivate(set) var chargedBytes: Int
    public fileprivate(set) var error: String?
}

public struct BatchTicket: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let steps: [StepProgress]
    public let maxBytes: Int
    public let parallelism: Int
    public let expires: Date
}

/// A bounded, foreground DAG executor. The parent reserves each running step's entire allowance
/// before starting it, so failures, retries or concurrent siblings cannot overdraw the group budget.
public actor ReviewBatch {
    private struct Child: Sendable {
        let engine: ReviewEngine
        let ticket: ReviewTicket
    }
    private struct Batch: Sendable {
        let ticket: BatchTicket
        let parent: Record
        let children: [Child]
        let permit: ReviewPermit
    }
    private let library: Library
    private let workers: [UUID: ReviewWorker]
    private static let kind = "lifeos.review-batch.v1"
    private var batch: Batch?
    private var preparing = false
    private var executing = false
    private var stopRequested: RunState?

    public init(library: Library, workers: [ReviewWorker]) throws {
        guard (1...16).contains(workers.count), Set(workers.map(\.id)).count == workers.count,
              workers.allSatisfy({ !$0.role.isEmpty && $0.role.utf8.count <= 128 && (1...4).contains($0.concurrentLimit) })
        else { throw ReviewError.invalidScope }
        self.library = library
        self.workers = Dictionary(uniqueKeysWithValues: workers.map { ($0.id, $0) })
    }

    public func prepare(steps: [ReviewStep], maxBytes: Int, parallelism: Int = 2) async throws -> BatchTicket {
        try await prepare(steps, budget: maxBytes, parallelism: parallelism, retryOf: nil)
    }

    /// Retry only unfinished work after an explicit stop or a partial failure. Unspent budget,
    /// not the original limit, is the ceiling. The returned ticket needs fresh owner approval.
    public func prepareRetry(_ previous: Reference) async throws -> BatchTicket {
        let prior = try await library.latest(previous)
        guard previous == prior.ref, prior.kind == "task", prior.content.fields["task"] == Self.kind,
              prior.content.fields["retryID"] == nil,
              let state = RunState(rawValue: prior.content.fields["state"] ?? ""),
              [.paused, .partial, .failed].contains(state),
              let payload = prior.content.payload, let budget = Int(prior.content.fields["maxBytes"] ?? ""),
              let parallelism = Int(prior.content.fields["parallelism"] ?? ""), (1...8_388_608).contains(budget)
        else { throw ReviewError.invalidScope }
        let rows = try JSONDecoder().decode([StepProgress].self, from: payload)
        guard (1...32).contains(rows.count), rows.allSatisfy({ (0...131_072).contains($0.chargedBytes) })
        else { throw ReviewError.invalidScope }
        let completed = Set(rows.filter { $0.state == .completed }.map(\.step.id))
        let steps = rows.filter { $0.state != .completed }.map { row in
            ReviewStep(id: row.step.id, workerID: row.step.workerID, inputs: row.step.inputs,
                       after: row.step.after.filter { !completed.contains($0) }, maxBytes: row.step.maxBytes)
        }
        let remaining = budget - rows.reduce(0) { $0 + $1.chargedBytes }
        return try await prepare(steps, budget: remaining, parallelism: parallelism, retryOf: previous)
    }

    /// Explicit host takeover after a restart. Inspect every child before deciding what remains.
    /// A child may have completed after the last parent checkpoint. Pause every unfinished
    /// child with a version check in the same transaction as the parent.
    public func recoverInterrupted(_ previous: Reference) async throws -> Record {
        guard batch == nil, !preparing else { throw ReviewError.busy }
        let parent = try await library.latest(previous)
        guard previous == parent.ref, parent.kind == "task", parent.content.fields["task"] == Self.kind,
              let parentState = RunState(rawValue: parent.content.fields["state"] ?? ""),
              [.running, .awaitingApproval].contains(parentState), let payload = parent.content.payload else {
            throw ReviewError.invalidScope
        }
        var rows = try JSONDecoder().decode([StepProgress].self, from: payload)
        guard (1...32).contains(rows.count), rows.count <= parent.content.links.count,
              rows.map(\.run) == Array(parent.content.links.prefix(rows.count)),
              rows.allSatisfy({ (0...131_072).contains($0.chargedBytes) }) else { throw ReviewError.invalidScope }
        var changes = [Change]()
        for i in rows.indices {
            let child = try await library.latest(rows[i].run)
            let fields = child.content.fields
            guard child.kind == "run", fields["parentID"] == parent.id.uuidString,
                  fields["agentID"] == rows[i].step.workerID.uuidString,
                  fields["stepID"] == rows[i].step.id.uuidString,
                  let status = RunState(rawValue: fields["state"] ?? "") else { throw ReviewError.invalidScope }
            rows[i].run = child.ref
            if status.isTerminal || status == .paused {
                rows[i].state = status
            } else {
                guard status.permits(.paused) else { throw ReviewError.invalidScope }
                rows[i].state = .paused
                var content = child.content
                content.fields["state"] = RunState.paused.rawValue
                content.fields["read"] = "expired"
                content.fields["draft"] = "expired"
                changes.append(.revise(base: child.ref, content: content))
            }
        }
        let final: RunState = rows.allSatisfy({ $0.state == .completed }) ? .completed : .paused
        return try await checkpoint(parent, rows: rows, state: final, additional: changes)
    }

    private func validate(_ steps: [ReviewStep], budget: Int, parallelism: Int) throws {
        guard (1...32).contains(steps.count), (1...4).contains(parallelism),
              Set(steps.map(\.id)).count == steps.count else { throw ReviewError.invalidScope }
        for step in steps {
            guard let worker = workers[step.workerID], (1...64).contains(step.inputs.count),
                  Set(step.inputs).count == step.inputs.count, Set(step.after).count == step.after.count,
                  Set(step.inputs).isSubset(of: worker.allowed),
                  step.inputs.allSatisfy({ $0.revision != nil && $0.library == library.id })
            else { throw ReviewError.invalidScope }
            guard (1...131_072).contains(step.maxBytes),
                  step.maxBytes <= (worker.model?.maxInputBytes ?? 131_072) else { throw ReviewError.overBudget }
        }
        guard (1...8_388_608).contains(budget), steps.reduce(0, { $0 + $1.maxBytes }) <= budget
        else { throw ReviewError.overBudget }
        var sorted = Set<UUID>()
        while sorted.count < steps.count {
            let next = steps.filter { !sorted.contains($0.id) && Set($0.after).isSubset(of: sorted) }
            guard !next.isEmpty else { throw ReviewError.invalidScope }
            sorted.formUnion(next.map(\.id))
        }
    }

    private func prepare(_ steps: [ReviewStep], budget: Int, parallelism: Int, retryOf: Reference?) async throws -> BatchTicket {
        guard batch == nil, !preparing else { throw ReviewError.busy }
        try validate(steps, budget: budget, parallelism: parallelism)
        preparing = true
        defer { preparing = false }
        let id = UUID()
        let expires = Date.now.addingTimeInterval(600)
        let permit = ReviewPermit(expires: expires)
        var progress = [StepProgress]()
        var children = [Child]()
        do {
            for step in steps {
                guard let worker = workers[step.workerID] else { throw ReviewError.invalidScope }
                let context = ReviewEngine.BatchContext(parent: id, step: step.id, agent: worker.id, permit: permit)
                let engine = ReviewEngine(library: library, model: worker.model, batch: context)
                let request = try await engine.prepare(inputs: step.inputs, maxBytes: step.maxBytes)
                children.append(Child(engine: engine, ticket: request))
                let audit = try await library.read(Reference(library: library.id, object: request.id))
                progress.append(StepProgress(step: step, role: worker.role, model: request.modelName,
                                             state: .queued, run: audit.ref, chargedBytes: 0, error: nil))
            }
            let ticket = BatchTicket(id: id, steps: progress, maxBytes: budget, parallelism: parallelism, expires: expires)
            let content = Content(
                title: Locale.preferredLanguages.first?.hasPrefix("zh") == true ? "分组复核" : "Review batch",
                links: progress.map(\.run) + [retryOf].compactMap { $0 },
                fields: [
                    "task": Self.kind, "state": RunState.awaitingApproval.rawValue, "send": "denied",
                    "maxBytes": String(budget), "parallelism": String(parallelism), "chargedBytes": "0",
                    "externalCalls": "0"
                ], payload: try JSONEncoder().encode(progress))
            var changes = [Change.create(id: id, kind: "task", content: content)]
            if let retryOf {
                // CAS the old parent together with its successor. Two windows cannot spend
                // the same remaining allowance, even after the active process restarts.
                var old = try await library.read(retryOf).content
                guard old.fields["retryID"] == nil else { throw ReviewError.invalidScope }
                old.fields["retryID"] = id.uuidString
                changes.append(.revise(base: retryOf, content: old))
            }
            let records = try await library.commit(changes, reason: "batch.requested")
            guard let parent = records.first else { throw ReviewError.persistence }
            batch = Batch(ticket: ticket, parent: parent, children: children, permit: permit)
            return ticket
        } catch {
            permit.revoke()
            let opened = children
            await Task { await Self.revoke(opened) }.value
            throw error
        }
    }

    public func approve(_ ticket: BatchTicket, read: Bool, draft: Bool, send: Bool) async throws -> Record {
        guard let current = batch, ticket == current.ticket, !executing else { throw ReviewError.approvalRequired }
        executing = true
        defer { executing = false; batch = nil; stopRequested = nil }
        let job = Task {
            if !read || !draft || send {
                current.permit.revoke()
                self.stopRequested = .cancelled
            }
            do { return try await self.execute(current) }
            catch {
                current.permit.revoke()
                await Self.revoke(current.children)
                throw error
            }
        }
        return try await withTaskCancellationHandler {
            try await job.value
        } onCancel: {
            current.permit.revoke()
            Task { await Self.revoke(current.children) }
        }
    }

    /// Pausing revokes the entire batch first, then asks each provider to stop. Reopening does
    /// not resume automatically. Call prepareRetry after the current approval returns a record.
    public func stop(id: UUID, pause: Bool = false) async throws {
        guard let current = batch, current.ticket.id == id, executing, current.permit.revoke()
        else { throw ReviewError.alreadyFinished }
        stopRequested = pause ? .paused : .cancelled
        await Self.revoke(current.children)
    }

    private static func revoke(_ children: [Child]) async {
        await withTaskGroup(of: Void.self) { group in
            for child in children {
                group.addTask { try? await child.engine.revoke(child.ticket.id) }
            }
        }
    }

    private func ready(_ rows: [StepProgress], limit: Int) -> [Int] {
        let completed = Set(rows.filter { $0.state == .completed }.map(\.step.id))
        var wave: [Int] = []
        var counts = [UUID: Int]()
        for (i, row) in rows.enumerated() where row.state == .queued {
            let id = row.step.workerID
            guard Set(row.step.after).isSubset(of: completed), let worker = workers[id],
                  counts[id, default: 0] < worker.concurrentLimit else { continue }
            wave.append(i)
            counts[id, default: 0] += 1
            if wave.count == limit { break }
        }
        return wave
    }

    private func execute(_ plan: Batch) async throws -> Record {
        var rows = plan.ticket.steps
        var parent = plan.parent
        while stopRequested == nil {
            do { try plan.permit.check() }
            catch { stopRequested = .cancelled; break }
            let wave = ready(rows, limit: plan.ticket.parallelism)
            if wave.isEmpty { break }
            for i in wave {
                rows[i].state = .running
                rows[i].chargedBytes = rows[i].step.maxBytes
            }
            parent = try await checkpoint(parent, rows: rows, state: .running)
            await withTaskGroup(of: (Int, ReviewError?).self) { group in
                for i in wave {
                    let child = plan.children[i]
                    group.addTask {
                        do {
                            _ = try await child.engine.approve(child.ticket, read: true, draft: true, send: false)
                            return (i, nil)
                        } catch { return (i, error as? ReviewError ?? .persistence) }
                    }
                }
                for await (i, error) in group {
                    rows[i].state = error == nil ? .completed : .failed
                    rows[i].error = error?.rawValue
                }
            }
            for i in wave { rows[i].run = try await library.latest(rows[i].run).ref }
            parent = try await checkpoint(parent, rows: rows, state: .running)
        }
        let done = rows.filter { $0.state == .completed }.count
        let state: RunState
        if done == rows.count { state = .completed }
        else if let requested = stopRequested { state = requested }
        else { state = done > 0 ? .partial : .failed }
        plan.permit.revoke()
        await Self.revoke(plan.children)
        for i in rows.indices where rows[i].state == .queued {
            rows[i].state = state == .paused ? .paused : .cancelled
            rows[i].error = stopRequested == nil ? "dependency" : ReviewError.revoked.rawValue
            rows[i].run = try await library.latest(rows[i].run).ref
        }
        return try await checkpoint(parent, rows: rows, state: state)
    }

    private func checkpoint(_ parent: Record, rows: [StepProgress], state: RunState,
                            additional: [Change] = []) async throws -> Record {
        var content = parent.content
        content.fields["state"] = state.rawValue
        content.fields["chargedBytes"] = String(rows.reduce(0) { $0 + $1.chargedBytes })
        content.fields["completedSteps"] = String(rows.filter { $0.state == .completed }.count)
        content.links.replaceSubrange(0..<rows.count, with: rows.map(\.run))
        content.payload = try JSONEncoder().encode(rows)
        let saved = try await library.commit([.revise(base: parent.ref, content: content)] + additional,
                                             reason: "batch." + state.rawValue)
        guard let result = saved.first else { throw ReviewError.persistence }
        return result
    }
}
