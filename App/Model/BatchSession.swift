import Foundation
import LifeAgent
import LifeCore
import Observation

struct BatchInput: Identifiable, Sendable {
    let excerpt: Excerpt
    let label: String
    var id: Reference { excerpt.ref }
    var bytes: Int { excerpt.text.utf8.count }
    var isClaim: Bool { ["claim", "memory", "artifact"].contains(excerpt.kind) }
}

struct BatchAssignment: Identifiable, Sendable {
    let id = UUID()
    let worker = UUID()
    var name: String
    var method: ReviewProvider = .sources
    var included: Set<Reference>
    var waitForPrevious = false
}

private extension ReviewProvider {
    var batchModel: (any LocalReviewModel)? {
        switch self {
        case .sources: nil
        #if canImport(FoundationModels)
        case .apple: AppleReviewModel()
        #endif
        }
    }

    static func matching(_ name: String) throws -> Self {
        if name == "LifeOS · Source comparison" { return .sources }
        #if canImport(FoundationModels)
        if name == AppleReviewModel().name { return .apple }
        #endif
        throw ReviewError.unavailable
    }
}

/// A sheet owns its own review tickets. A restored record can be inspected and
/// explicitly reapproved, but never becomes a live ticket by being opened.
@MainActor
@Observable
final class BatchSession {
    enum Phase { case loading, editing, preparing, awaiting, running, stopping, results }

    private(set) var phase = Phase.loading
    private(set) var items: [BatchInput] = []
    private(set) var omitted = 0
    private(set) var ticket: BatchTicket?
    private(set) var parent: Record?
    private(set) var rows: [StepProgress] = []
    private(set) var children: [UUID: Record] = [:]
    private(set) var session: OpenLibrary?
    var assignments: [BatchAssignment] = []
    var parallelism = 2
    var reserveRetry = true
    private var engine: ReviewBatch?
    private var closed = false

    var inputBytes: Int { assignments.reduce(0) { $0 + bytes(for: $1) } }
    var ceiling: Int { inputBytes * (reserveRetry ? 2 : 1) }
    var isRecovered: Bool { session?.store.isRecovered == true }
    var state: RunState? { parent?.content.fields["state"].flatMap(RunState.init(rawValue:)) }
    var remaining: Int {
        let fields = parent?.content.fields ?? [:]
        let limit = Int(fields["maxBytes"] ?? "") ?? 0
        let spent = Int(fields["chargedBytes"] ?? "") ?? 0
        guard (0...8_388_608).contains(limit), (0...limit).contains(spent) else { return 0 }
        return limit - spent
    }

    var canRetry: Bool {
        guard phase == .results, let state, [.paused, .partial, .failed].contains(state),
              parent?.content.fields["retryID"] == nil else { return false }
        return rows.contains { $0.state != .completed }
    }

    var retryBytes: Int {
        rows.filter { $0.state != .completed }.reduce(0) { $0 + $1.step.maxBytes }
    }

    var canRecover: Bool {
        guard let session, phase == .results, let parent, let state,
              state == .running || state == .awaitingApproval else { return false }
        return !session.liveRuns.contains(parent.id) && !rows.contains { session.liveRuns.contains($0.run.object) }
    }

    var configurationIssue: String? {
        guard phase == .editing else { return nil }
        let names = assignments.map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard Set(names).count == names.count, names.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 128 }) else {
            return tr("Give each task a short, distinct name.")
        }
        for item in assignments {
            guard !item.included.isEmpty else { return fmt("Select at least one item for %@.", item.name) }
            let limit = item.method.batchModel?.maxInputBytes ?? 131_072
            if bytes(for: item) > limit { return fmt("%@ exceeds its %lld byte limit.", item.name, limit) }
        }
        return nil
    }

    var canPrepare: Bool {
        phase == .editing && (2...4).contains(assignments.count) && configurationIssue == nil
    }

    func bytes(for assignment: BatchAssignment) -> Int {
        items.filter { assignment.included.contains($0.id) }.reduce(0) { $0 + $1.bytes }
    }

    func resize(_ count: Int) {
        guard phase == .editing, (2...4).contains(count) else { return }
        while assignments.count < count {
            assignments.append(BatchAssignment(
                name: fmt("Task %lld", assignments.count + 1), included: Set(items.filter(\.isClaim).map(\.id))))
        }
        if count < assignments.count { assignments.removeLast(assignments.count - count) }
        parallelism = min(count, parallelism)
    }

    func load(_ refs: [Reference], in session: OpenLibrary) async throws {
        guard self.session == nil, (1...64).contains(refs.count), Set(refs).count == refs.count,
              refs.allSatisfy({ $0.library == session.store.id }) else { throw ReviewError.invalidScope }
        self.session = session
        if refs.count == 1, let first = refs.first, first.fragment == nil {
            let item = try await session.store.read(first)
            if item.kind == "task", item.content.fields["task"] == "lifeos.review-batch.v1" {
                try await display(item)
                return
            }
        }
        guard refs.allSatisfy({ $0.revision != nil }) else { throw ReviewError.invalidScope }
        var visible = [BatchInput]()
        var lastIssue: ReviewError = .inaccessible
        for ref in refs {
            try Task.checkCancellation()
            do { visible.append(try await project(ref, from: session)) }
            catch let problem as ReviewError {
                lastIssue = problem
                omitted += 1
            }
        }
        guard !visible.isEmpty else { throw lastIssue }
        items = visible
        phase = .editing
        resize(2)
        let evidence = visible.filter { !$0.isClaim }
        if evidence.isEmpty || evidence.count == 1 {
            for i in assignments.indices { assignments[i].included = Set(visible.map(\.id)) }
        } else {
            for (index, item) in evidence.enumerated() { assignments[index % 2].included.insert(item.id) }
        }
    }

    private func project(_ ref: Reference, from session: OpenLibrary) async throws -> BatchInput {
        let item: Excerpt
        do { item = try await session.store.excerpt(ref, as: .selection([ref])) }
        catch LibraryError.unavailable { throw ReviewError.inaccessible }
        guard item.text.utf8.count <= 131_072 else { throw ReviewError.overBudget }
        guard !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ReviewError.missingText }
        let record = try await session.store.read(ref)
        let label = [record.content.title, record.fragment(ref)?.location].compactMap { $0 }.joined(separator: " · ")
        return BatchInput(excerpt: item, label: label)
    }

    func prepare() async throws {
        guard let session, canPrepare else { throw ReviewError.invalidScope }
        phase = .preparing
        let plan = assignments
        let budget = ceiling, parallel = parallelism
        do {
            var steps = [ReviewStep]()
            var workers = [ReviewWorker]()
            for (index, assignment) in plan.enumerated() {
                let inputs = items.filter { assignment.included.contains($0.id) }
                guard inputs.count == assignment.included.count else { throw ReviewError.invalidScope }
                if assignment.method != .sources,
                   !inputs.contains(where: { !$0.isClaim && !["review", "run"].contains($0.excerpt.kind) }) {
                    throw ReviewError.missingEvidence
                }
                let after = index > 0 && assignment.waitForPrevious ? [plan[index - 1].id] : []
                steps.append(ReviewStep(id: assignment.id, workerID: assignment.worker,
                                        inputs: inputs.map(\.id), after: after, maxBytes: bytes(for: assignment)))
                workers.append(ReviewWorker(id: assignment.worker, role: assignment.name,
                                             allowed: assignment.included, model: assignment.method.batchModel))
            }
            let selected = Set(steps.flatMap(\.inputs))
            let preview = try await projectAll(items.map(\.id).filter(selected.contains), in: session)
            let runner = try ReviewBatch(library: session.store, workers: workers)
            let proposal = try await runner.prepare(steps: steps, maxBytes: budget, parallelism: parallel)
            try await receive(proposal, from: runner, preview: preview, session: session)
        } catch {
            if phase == .preparing { phase = .editing }
            throw error
        }
    }

    private func projectAll(_ refs: [Reference], in session: OpenLibrary) async throws -> [BatchInput] {
        var result = [BatchInput](), seen = Set<Reference>()
        for ref in refs where seen.insert(ref).inserted {
            try Task.checkCancellation()
            guard seen.count <= 64 else { throw ReviewError.invalidScope }
            result.append(try await project(ref, from: session))
        }
        return result
    }

    private func receive(_ proposal: BatchTicket, from runner: ReviewBatch,
                         preview: [BatchInput], session: OpenLibrary) async throws {
        ticket = proposal
        engine = runner
        items = preview
        rows = proposal.steps
        parent = nil
        children = [:]
        session.liveRuns.insert(proposal.id)
        session.liveRuns.formUnion(rows.map(\.run.object))
        session.changed()
        phase = .awaiting
        if closed || Task.isCancelled {
            try await Task { try await self.decline() }.value
            throw CancellationError()
        }
    }

    func approve(read: Bool, draft: Bool, restored: Bool) async throws {
        guard phase == .awaiting, let ticket, let engine, read, draft, !isRecovered || restored,
              !closed else { throw ReviewError.approvalRequired }
        phase = .running
        try await finish(engine: engine, ticket: ticket, approved: true)
    }

    func decline() async throws {
        guard phase == .awaiting, let ticket, let engine else { throw ReviewError.approvalRequired }
        phase = .stopping
        try await finish(engine: engine, ticket: ticket, approved: false)
    }

    private func finish(engine: ReviewBatch, ticket: BatchTicket, approved: Bool) async throws {
        guard let session else { throw WorkspaceError.missingLibrary }
        defer {
            session.liveRuns.remove(ticket.id)
            session.liveRuns.subtract(ticket.steps.map(\.run.object))
            session.changed()
            self.engine = nil
            self.ticket = nil
            items = []
            phase = .results
        }
        let result = try await engine.approve(ticket, read: approved, draft: approved, send: false)
        try await display(result)
    }

    func stop(pause: Bool) async throws {
        guard phase == .running, let ticket, let engine else { return }
        phase = .stopping
        do { try await engine.stop(id: ticket.id, pause: pause) }
        catch {
            if phase == .stopping { phase = .running }
            throw error
        }
    }

    func close() async {
        closed = true
        if phase == .awaiting { try? await decline() }
        else if phase == .running { try? await stop(pause: false) }
    }

    /// Observe committed child states. A stale poll cannot overwrite the final result.
    func refresh() async throws {
        guard let session, let ticket, phase == .running else { return }
        let ref = Reference(library: session.store.id, object: ticket.id)
        let updated = try await session.store.read(ref)
        try await display(updated, refreshing: ticket.id)
    }

    private func display(_ record: Record, refreshing: UUID? = nil) async throws {
        guard let session, record.kind == "task", record.content.fields["task"] == "lifeos.review-batch.v1",
              let payload = record.content.payload else { throw LibraryError.malformed }
        let snapshot = try JSONDecoder().decode([StepProgress].self, from: payload)
        guard (1...32).contains(snapshot.count), Set(snapshot.map(\.step.id)).count == snapshot.count,
              snapshot.map(\.run) == Array(record.content.links.prefix(snapshot.count)),
              snapshot.allSatisfy({ (1...64).contains($0.step.inputs.count) && (1...131_072).contains($0.step.maxBytes) })
        else { throw LibraryError.malformed }
        var records = [UUID: Record]()
        for row in snapshot {
            let child = try await (row.state.isTerminal ? session.store.read(row.run) : session.store.latest(row.run))
            guard child.kind == "run", child.content.fields["parentID"] == record.id.uuidString,
                  child.content.fields["stepID"] == row.step.id.uuidString,
                  child.content.fields["agentID"] == row.step.workerID.uuidString,
                  child.content.fields["model"] == row.model,
                  Array(child.content.links.prefix(row.step.inputs.count)) == row.step.inputs else {
                throw LibraryError.malformed
            }
            records[row.step.id] = child
        }
        if let refreshing {
            guard phase == .running, ticket?.id == refreshing else { return }
        } else { phase = .results }
        parent = record
        rows = snapshot
        children = records
    }

    func state(for row: StepProgress) -> RunState {
        guard let value = children[row.step.id]?.content.fields["state"], let child = RunState(rawValue: value),
              child != .awaitingApproval else { return row.state }
        return child
    }

    func artifact(for row: StepProgress) -> Reference? {
        guard let child = children[row.step.id], state(for: row) == .completed,
              let value = child.content.fields["artifactID"], let id = UUID(uuidString: value) else { return nil }
        return child.content.links.dropFirst(row.step.inputs.count).first { $0.object == id }
    }

    private func restoredRunner(_ session: OpenLibrary) throws -> ReviewBatch {
        var workers = [ReviewWorker]()
        for row in rows {
            let provider = try ReviewProvider.matching(row.model)
            workers.append(ReviewWorker(id: row.step.workerID, role: row.role,
                                        allowed: Set(row.step.inputs), model: provider.batchModel))
        }
        return try ReviewBatch(library: session.store, workers: workers)
    }

    func recover() async throws {
        guard let session, canRecover, let parent else { throw WorkspaceError.stale }
        phase = .preparing
        defer { phase = .results; session.changed() }
        let runner = try restoredRunner(session)
        try await display(runner.recoverInterrupted(parent.ref))
    }

    func retry() async throws {
        guard let session, canRetry, let parent else { throw WorkspaceError.stale }
        guard retryBytes <= remaining else { throw ReviewError.overBudget }
        phase = .preparing
        do {
            let pending = rows.filter { $0.state != .completed }
            let preview = try await projectAll(pending.flatMap(\.step.inputs), in: session)
            let runner = try restoredRunner(session)
            let proposal = try await runner.prepareRetry(parent.ref)
            try await receive(proposal, from: runner, preview: preview, session: session)
        } catch {
            if phase == .preparing { phase = .results }
            throw error
        }
    }
}
