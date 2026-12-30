import Foundation
import LifeCore

/// Shared by all active roots on the same physical library. Ready children
/// never hold a database transaction while waiting for another worker.
actor WorkerSlots {
    private struct Waiter {
        let id: UUID
        let limit: Int
        let resume: CheckedContinuation<Void, any Error>
    }
    private var waiting: [UUID: [Waiter]] = [:]
    private var occupied: [UUID: Int] = [:]

    func acquire(_ worker: AgentDefinition) async throws {
        let id = worker.id
        let limit = worker.environment.concurrency
        try Task.checkCancellation()
        if occupied[id, default: 0] < limit {
            occupied[id, default: 0] += 1
            return
        }
        let token = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiting[id, default: []].append(Waiter(id: token, limit: limit, resume: continuation))
            }
        } onCancel: {
            Task { await self.cancel(token, worker: id) }
        }
    }

    private func cancel(_ token: UUID, worker: UUID) {
        if let i = waiting[worker]?.firstIndex(where: { $0.id == token }) {
            waiting[worker]?.remove(at: i).resume.resume(throwing: CancellationError())
        }
    }

    func release(_ worker: AgentDefinition) {
        let id = worker.id
        occupied[id, default: 0] -= 1
        if let next = waiting[id]?.first, occupied[id, default: 0] < next.limit {
            occupied[id, default: 0] += 1
            waiting[id]?.removeFirst().resume.resume()
        }
        if waiting[id]?.isEmpty == true { waiting[id] = nil }
        if occupied[id] == 0 { occupied[id] = nil }
    }
}

/// A node waits for every predecessor, then evaluates any/all branch selection.
/// Branches suppressed by a predicate propagate "skipped"; failures
/// block their descendants and do not masquerade as a false condition.
private struct WorkflowDriver: Sendable {
    let executor: StepExecutor
    let slots: WorkerSlots
    var journal: RunJournal { executor.journal }
    var plan: ControlPlan { executor.plan }
    var permit: ExecutionPermit { executor.permit }

    private struct Finished: Sendable {
        let node: WorkflowNode
        let error: ExecutionIssue?
    }

    /// A decision is actionable only if the host can display its exact values.
    /// Do not reserve a call or create a human receipt before actual approval.
    private func requestDecision(_ node: WorkflowNode, in run: WorkflowRun) async throws -> String? {
        do {
            let material = try await plan.material(for: node, in: run)
            try Task.checkCancellation()
            try await journal.write("human.requested", scope: material.scope) { current in
                guard material.bytes <= current.budget.maxBytes - current.spend.bytes else {
                    throw ControlFailure.budgetExceeded
                }
                try current.change(node.id) { $0.state = .awaitingApproval }
            }
            return nil
        } catch let error as ControlFailure where error == .invalidScope || error == .invalidMapping || error == .budgetExceeded {
            // Pause, cancellation and revocation take priority. Use a checked
            // write, including the permit check inside the final transaction.
            try Task.checkCancellation()
            try permit.check()
            try await journal.write("step.failed") { current in
                try current.change(node.id) { step in
                    step.state = .failed
                    step.error = error.rawValue
                    step.finishedMS = controlTime()
                }
            }
            return error.rawValue
        }
    }

    func drive() async throws -> SavedRun {
        let failure = await withTaskGroup(of: Finished.self, returning: String?.self) { group in
            var running = Set<UUID>(), counts = [UUID: Int](), gate = executor.approval.gate
            var failure: String?
            let limit = plan.workflow.value.budget.parallelism
            do {
                while true {
                    try permit.check()
                    if running.count < limit {
                        for node in plan.graph.order where running.count < limit && !running.contains(node.id) {
                            let run = await journal.snapshot.value
                            guard run.step(node.id)?.state == .queued else { continue }
                            let edges = plan.graph.incoming[node.id] ?? []
                            guard edges.allSatisfy({ run.step($0.from)?.state.finished == true }) else { continue }
                            if !run.acceptsInputs(for: node, edges: edges) {
                                try await journal.write("branch.skipped") { current in
                                    try current.change(node.id) {
                                        $0.state = .skipped
                                        $0.finishedMS = controlTime()
                                    }
                                }
                                continue
                            }
                            if node.kind == .approval {
                                guard gate == node.id else {
                                    if let code = try await requestDecision(node, in: run), failure == nil { failure = code }
                                    continue
                                }
                                gate = nil
                            }
                            let worker = plan.agent(node)
                            if let worker, counts[worker.id, default: 0] >= worker.environment.concurrency { continue }
                            if let worker { counts[worker.id, default: 0] += 1 }
                            running.insert(node.id)
                            group.addTask {
                                do {
                                    if let worker { try await slots.acquire(worker) }
                                    do {
                                        try await journal.start(node)
                                        try await executor.execute(node)
                                    } catch {
                                        if let worker { await slots.release(worker) }
                                        throw error
                                    }
                                    if let worker { await slots.release(worker) }
                                    return Finished(node: node, error: nil)
                                } catch {
                                    return Finished(node: node, error: ExecutionIssue(error))
                                }
                            }
                        }
                    }
                    guard let done = await group.next() else { break }
                    running.remove(done.node.id)
                    if let id = done.node.agentID { counts[id, default: 0] -= 1 }
                    if let issue = done.error {
                        if failure == nil { failure = issue.code }
                        if issue.state == .cancelled { permit.stop(.cancelled) }
                        try await journal.failed(done.node.id, code: issue.code, state: issue.state)
                        if issue.state == .reconciling || permit.reason != nil {
                            group.cancelAll()
                            break
                        }
                    }
                }
            } catch {
                failure = ExecutionIssue(error).code
                if permit.reason == nil { permit.stop(.paused) }
                group.cancelAll()
            }
            return failure
        }
        // The caller can be cancelled by a closing window. Its write must not
        // inherit cancellation, nor expose any late body or publish an output.
        let reason = permit.reason
        let code = permit.timedOut ? ControlFailure.timedOut.rawValue :
            failure ?? (reason == .paused ? ControlFailure.revoked.rawValue : nil)
        return try await Task { try await journal.finish(failure: code) }.value
    }
}

public actor ControlScheduler {
    public nonisolated let store: ControlStore
    public nonisolated let registry: ToolRegistry
    private let perform: ModelOperation
    private let slots = WorkerSlots()
    private struct Pending: Sendable {
        let ticket: ControlTicket
        let plan: ControlPlan
        let deadline: ContinuousClock.Instant
    }
    private struct Active: Sendable {
        let permit: ExecutionPermit
        let job: Task<SavedRun, any Error>
    }
    private var pending: [UUID: Pending] = [:]
    private var active: [UUID: Active] = [:]
    private var stopped = false
    private var reviewGeneration = UUID()

    public init(library: Library, gateway: ModelGateway = ModelGateway()) {
        store = ControlStore(library: library)
        registry = ToolRegistry(library: library)
        perform = { prepared, check, stream in
            try await gateway.perform(prepared, authorize: check, stream: stream)
        }
    }

    init(library: Library, operation: @escaping ModelOperation) {
        store = ControlStore(library: library)
        registry = ToolRegistry(library: library)
        perform = operation
    }

    public var activeIDs: Set<UUID> { Set(active.keys) }

    /// Creating a record never executes it. A repeated explicit request ID
    /// cannot allocate a second budget or revive a completed/cancelled run.
    @discardableResult
    public func request(workflow: Reference, inputs: [Reference], id: UUID = UUID()) async throws -> SavedRun {
        guard !stopped else { throw ControlFailure.revoked }
        // Preserve idempotency even when an owner has since edited the
        // workflow or retired its tools. This path never authorizes a retry.
        if let previous = try? await store.run(id) {
            guard previous.value.workflow == workflow, previous.value.inputs == inputs,
                  previous.value.schedule == nil else { throw ControlFailure.duplicate }
            return previous
        }
        let plan = try await ControlPlan.make(store: store, registry: registry, workflow: workflow, inputs: inputs)
        let run = WorkflowRun(id: id, workflow: plan.workflow, inputs: inputs)
        let change = Change.create(id: id, kind: ControlKind.run, space: .restricted, content: try run.content())
        do {
            let record = try await store.library.commit([change], reason: "control.requested", request: id,
                                                        constraints: plan.constraints)[0]
            return try await store.run(record.ref.latest)
        } catch let problem as LibraryError where problem == .conflict || problem == .repeatedRequest {
            guard let previous = try? await store.run(id), previous.value.workflow == workflow,
                  previous.value.inputs == inputs, previous.value.schedule == nil else { throw ControlFailure.duplicate }
            return previous
        }
    }

    public func preview(_ base: Reference, validFor: TimeInterval = 600) async throws -> ControlTicket {
        let generation = reviewGeneration
        guard !stopped, active[base.object] == nil, (1...3_600).contains(validFor)
        else { throw ControlFailure.busy }
        let saved = try await store.run(base.object)
        guard saved.ref == base else { throw ControlFailure.stalePreview }
        let run = saved.value
        guard run.unsettled.isEmpty else { throw ControlFailure.reconciliationRequired }
        guard run.canRetry else { throw ControlFailure.blocked }
        guard (run.retryMS ?? 0) <= controlTime() else { throw ControlFailure.rateLimited }
        let plan = try await ControlPlan.make(store: store, registry: registry, workflow: run.workflow,
                                              inputs: run.inputs, resuming: run)
        let ticket = try await plan.review(saved, expires: .now.addingTimeInterval(validFor))
        guard generation == reviewGeneration else { throw ControlFailure.revoked }
        guard !stopped, active[base.object] == nil else { throw ControlFailure.busy }
        pending = pending.filter { $0.value.ticket.expires > Date() && $0.value.deadline > .now }
        guard pending.count < 64 else { throw ControlFailure.busy }
        pending[ticket.id] = Pending(ticket: ticket, plan: plan, deadline: .now.advanced(by: .seconds(validFor)))
        return ticket
    }

    public func discard(_ ticket: ControlTicket) { pending[ticket.id] = nil }

    /// An explicit decline is terminal. Closing a preview instead discards only
    /// the in-memory ticket. The historic approval fields are never grants.
    @discardableResult
    public func decline(_ ticket: ControlTicket) async throws -> SavedRun {
        guard let match = pending.removeValue(forKey: ticket.id) else { throw ControlFailure.stalePreview }
        return try await cancelInactive(match.ticket.run.ref, code: ControlFailure.declined.rawValue)
    }

    @discardableResult
    public func start(_ ticket: ControlTicket, approval: ControlApproval,
                      confirm: @escaping DeliveryConfirmation = { _ in false },
                      stream: @escaping @Sendable (StreamProgress) -> Void = { _ in }) async throws -> SavedRun {
        try await startApproved(ticket, approval: approval, parent: nil, confirm: confirm, stream: stream)
    }

    func startApproved(_ ticket: ControlTicket, approval: ControlApproval, parent: ReviewPermit?,
                       confirm: @escaping DeliveryConfirmation = { _ in false },
                       stream: @escaping @Sendable (StreamProgress) -> Void = { _ in }) async throws -> SavedRun {
        try parent?.check()
        guard !stopped, let item = pending.removeValue(forKey: ticket.id),
              item.ticket.run.ref == ticket.run.ref else { throw ControlFailure.stalePreview }
        let actual = item.ticket, id = actual.run.id
        guard actual.expires > Date(), item.deadline > .now else { throw ControlFailure.expired }
        guard active[id] == nil, active.count < 16 else { throw ControlFailure.busy }
        try approval.check(actual)
        pending = pending.filter { $0.value.ticket.run.id != id }
        let permit = ExecutionPermit(until: .now.addingTimeInterval(TimeInterval(actual.run.value.budget.timeoutSeconds)),
                                     parent: parent)
        let journal = RunJournal(run: actual.run, plan: item.plan, permit: permit)
        let executor = StepExecutor(plan: item.plan, registry: registry, permit: permit, approval: approval,
                                    journal: journal, perform: perform, approveDelivery: confirm, stream: stream)
        let driver = WorkflowDriver(executor: executor, slots: slots)
        let job = Task {
            do { try await journal.authorize(actual, approval: approval) }
            catch {
                // A stop may arrive after registration but before the approval
                // has committed. Honor it against the same CAS baseline without
                // ever fabricating an approved attempt or a model dispatch.
                guard permit.reason != nil else { throw error }
                let code = permit.timedOut ? ControlFailure.timedOut.rawValue : ControlFailure.revoked.rawValue
                return try await Task { try await journal.finish(failure: code) }.value
            }
            do { return try await driver.drive() }
            catch LibraryError.conflict {
                // A separate host may already have checkpointed this exact
                // attempt. Never overwrite it or claim a later attempt.
                // The observer cancels this job when a peer records recovery.
                // Read that checkpoint in a fresh, read-only task just like the
                // final write above, without inheriting cancelled task state.
                let updated = try await Task { [store] in try await store.run(id) }.value
                guard updated.value.approvalID == actual.id, updated.value.state != .running
                else { throw ControlFailure.stalePreview }
                return updated
            }
        }
        active[id] = Active(permit: permit, job: job)
        let timeout = Task {
            do {
                try await permit.token.waitForDeadline()
                permit.stop(.paused, timedOut: true)
                job.cancel()
            } catch { /* finished */ }
        }
        let observer = Task {
            var stamp: Int64?
            do {
                while !Task.isCancelled {
                    try await Task.sleep(for: .milliseconds(400))
                    stamp = try await journal.observe(since: stamp)
                }
            } catch {
                guard !Task.isCancelled else { return }
                permit.stop(.paused)
                job.cancel()
            }
        }
        defer {
            active[id] = nil
            timeout.cancel()
            observer.cancel()
            permit.token.revoke()
        }
        return try await withTaskCancellationHandler {
            try await job.value
        } onCancel: {
            permit.stop(.paused)
            job.cancel()
        }
    }

    @discardableResult
    public func stop(_ id: UUID, pause: Bool = false) async throws -> SavedRun {
        pending = pending.filter { $0.value.ticket.run.id != id }
        guard let worker = active[id] else { throw ControlFailure.blocked }
        worker.permit.stop(pause ? .paused : .cancelled)
        worker.job.cancel()
        return try await worker.job.value
    }

    @discardableResult
    public func cancelInactive(_ base: Reference) async throws -> SavedRun {
        try await cancelInactive(base, code: ControlFailure.revoked.rawValue)
    }

    private func cancelInactive(_ base: Reference, code: String) async throws -> SavedRun {
        guard active[base.object] == nil else { throw ControlFailure.busy }
        let saved = try await store.run(base)
        var run = saved.value
        guard base == saved.ref, run.canRetry else { throw ControlFailure.blocked }
        run.state = .cancelled
        run.error = code
        run.expiresMS = nil
        for i in run.steps.indices where !run.steps[i].state.finished { run.steps[i].state = .cancelled }
        return try await persist(run, over: saved.ref, reason: "control.cancelled")
    }

    /// No active ticket survives host shutdown. A run with a reserved external
    /// action can only transition to reconciliation, never back into the queue.
    @discardableResult
    public func recover(_ base: Reference) async throws -> SavedRun {
        guard active[base.object] == nil else { throw ControlFailure.busy }
        let saved = try await store.run(base)
        var run = saved.value
        guard base == saved.ref, run.state == .running else { throw ControlFailure.blocked }
        pending = pending.filter { $0.value.ticket.run.id != saved.id }
        for i in run.receipts.indices where run.receipts[i].state == .reserved {
            run.receipts[i].state = run.receipts[i].external ? .unknown : .failed
            run.receipts[i].finishedMS = controlTime()
            run.receipts[i].error = "interrupted"
        }
        let uncertain = Set(run.unsettled.map(\.nodeID))
        for i in run.steps.indices where !run.steps[i].state.finished {
            if uncertain.contains(run.steps[i].id) { run.steps[i].state = .reconciling }
            else if run.steps[i].state != .awaitingApproval { run.steps[i].state = .paused }
        }
        run.expiresMS = nil
        if run.steps.allSatisfy({ $0.state.finished }) { run.state = .completed }
        else {
            run.state = uncertain.isEmpty ? .paused : .reconciling
            run.error = "interrupted"
        }
        return try await persist(run, over: base, reason: "control.recovered")
    }

    /// A trusted owner checks the actual provider record. A known charge
    /// without a usable output closes this attempt; it never fabricates a report.
    @discardableResult
    public func reconcile(_ base: Reference, operation: UUID, fingerprint: String,
                          performed: Bool, proof: Data) async throws -> SavedRun {
        guard active[base.object] == nil, !proof.isEmpty, proof.count <= 65_536 else { throw ControlFailure.wrongReceipt }
        let saved = try await store.run(base)
        var run = saved.value
        guard saved.ref == base, run.state == .reconciling,
              let index = run.receipts.firstIndex(where: { $0.id == operation && $0.unresolved }),
              run.receipts[index].fingerprint == fingerprint else { throw ControlFailure.wrongReceipt }
        let node = run.receipts[index].nodeID
        run.receipts[index].state = performed ? .confirmed : .notSent
        run.receipts[index].resultDigest = digest(proof)
        run.receipts[index].finishedMS = controlTime()
        try run.change(node) { step in
            step.state = .failed
            step.error = performed ? "deliveredWithoutOutput" : "notSent"
        }
        if run.unsettled.isEmpty {
            let sent = run.receipts.contains { $0.state == .confirmed }
            run.state = sent ? .cancelled : .paused
            run.error = sent ? "deliveredWithoutOutput" : "notSent"
        }
        return try await persist(run, over: base, reason: "control.reconciled")
    }

    private func persist(_ input: WorkflowRun, over base: Reference, reason: String) async throws -> SavedRun {
        var run = input
        run.updatedMS = controlTime()
        try run.validate(library: store.library.id)
        let record = try await store.library.commit([.revise(base: base, content: try run.content())], reason: reason)[0]
        return SavedDefinition(record, run)
    }

    public func stopAll(pause: Bool = false) async {
        reviewGeneration = UUID()
        pending.removeAll()
        let jobs = Array(active.values)
        for worker in jobs {
            worker.permit.stop(pause ? .paused : .cancelled)
            worker.job.cancel()
        }
        await registry.revokeAll()
        for worker in jobs { _ = try? await worker.job.value }
    }

    public func shutdown() async {
        stopped = true
        await stopAll(pause: true)
    }
}
