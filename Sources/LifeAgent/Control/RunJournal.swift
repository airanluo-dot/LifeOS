import Foundation
import LifeCore
import Synchronization

/// A permit lasts for one invocation, and is invalidated synchronously even
/// while the journal is suspended waiting for a library transaction.
final class ExecutionPermit: Sendable {
    private let stopped = Mutex<(reason: RunState?, timedOut: Bool)>((nil, false))
    let token: ReviewPermit
    let expires: Date

    init(until expires: Date, parent: ReviewPermit? = nil) {
        self.expires = expires
        token = .init(expires: expires, parent: parent)
    }

    var reason: RunState? { stopped.withLock { $0.reason } }
    var timedOut: Bool { stopped.withLock { $0.timedOut } }

    func stop(_ state: RunState, timedOut: Bool = false) {
        stopped.withLock { previous in
            if previous.reason == nil || state == .cancelled { previous = (state, timedOut) }
        }
        token.revoke()
    }

    func check() throws {
        do { try token.check() }
        catch ReviewError.expired {
            stop(.paused, timedOut: true)
            throw ControlFailure.timedOut
        }
        catch { throw timedOut ? ControlFailure.timedOut : ControlFailure.revoked }
    }
}

struct StepProduct: Sendable {
    let output: Reference?
    let change: Change?
    let sources: [Reference]
    let lineage: [Reference]
    let branch: Bool?
}

/// Only a short journal mutation is serialized. Network work, local models,
/// transformations and MCP calls always take place outside the write section.
actor RunJournal {
    private let store: ControlStore
    private let permit: ExecutionPermit
    private let constraints: CommitConstraints
    private var saved: SavedRun
    private var locked = false
    private var waiters = [CheckedContinuation<Void, Never>]()

    init(run: SavedRun, plan: ControlPlan, permit: ExecutionPermit) {
        self.saved = run
        self.store = ControlStore(library: plan.library)
        self.permit = permit
        self.constraints = plan.constraints
    }

    private func lock() async {
        if !locked { locked = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func unlock() {
        if waiters.isEmpty { locked = false }
        else { waiters.removeFirst().resume() }
    }

    var snapshot: SavedRun { saved }

    @discardableResult
    func write(_ reason: String, check: Bool = true, scope: ScopedSelection? = nil,
               changes: [Change] = [],
               edit: @Sendable (inout WorkflowRun) throws -> Void) async throws -> SavedRun {
        await lock()
        defer { unlock() }
        if check { try permit.check() }
        var next = saved.value
        try edit(&next)
        next.updatedMS = controlTime()
        try next.validate(library: store.library.id)
        let condition = check ? CommitConstraints(
            current: constraints.current,
            selections: constraints.selections + [scope].compactMap { $0 },
            absent: constraints.absent
        ) : nil
        let update = Change.revise(base: saved.ref, content: try next.content())
        let authorization = permit
        let records = try await store.library.commit(changes + [update], author: "agent.control",
            reason: "control." + reason, constraints: condition, beforeCommit: {
                if check { try authorization.check() }
            })
        guard let record = records.last else { throw ControlFailure.persistence }
        saved = SavedDefinition(record, next)
        return saved
    }

    func authorize(_ ticket: ControlTicket, approval: ControlApproval) async throws {
        struct Binding: Encodable {
            let id: UUID
            let base: Reference
            let configuration: Reference
            let assignments: [String: [Reference]]
            let tools: [String]
            let catalogRevision: Reference?
            let capabilities: [ToolDefinition]
            let localService: Bool
            let externalConfirmation: Bool
            let recovered: Bool
            let gate: UUID?
            let expiresMS: Int64
        }
        let expiry = Int64(permit.expires.timeIntervalSince1970 * 1_000)
        let names = approval.tools.map { $0.agent.uuidString + "/" + $0.tool }.sorted()
        let assignments = Dictionary(uniqueKeysWithValues: ticket.assignments.map { ($0.key.uuidString, $0.value) })
        let basis = Binding(id: ticket.id, base: ticket.run.ref, configuration: ticket.workflow.ref, assignments: assignments,
                            tools: names, catalogRevision: ticket.catalogRevision,
                            capabilities: ticket.tools, localService: approval.loopback,
                            externalConfirmation: approval.requestRemoteApproval, recovered: approval.confirmedRecovery,
                            gate: approval.gate, expiresMS: expiry)
        let fingerprint = digest(try controlData(basis))
        try await write("approved") { run in
            guard run.canRetry, run.attempt < 512 else { throw ControlFailure.invalidRun }
            if run.attempt == 0 {
                guard run.toolBindings.isEmpty else { throw ControlFailure.invalidRun }
                run.toolBindings = try ticket.tools.map(ControlTool.init)
            } else {
                try run.checkToolBindings(against: ticket.tools)
            }
            run.state = .running
            run.attempt += 1
            run.error = nil
            run.retryMS = nil
            run.approvalID = ticket.id
            run.approvalDigest = fingerprint
            run.approvedTools = names
            run.expiresMS = expiry
            for index in run.steps.indices where !run.steps[index].state.finished {
                run.steps[index].reset(nextPass: false)
            }
        }
    }

    func start(_ node: WorkflowNode) async throws {
        try await write("step.started") { run in
            try run.change(node.id) { step in
                guard step.state == .queued, step.attempt < 512 else { throw ControlFailure.invalidRun }
                step.attempt += 1
                step.startedMS = controlTime()
                step.state = .running
            }
        }
    }

    func reserve(_ receipt: ControlReceipt, scope: ScopedSelection) async throws {
        try receipt.validate()
        try await write("call.reserved", scope: scope) { run in
            guard let step = run.step(receipt.nodeID), step.state == .running,
                  step.attempt == receipt.attempt, receipt.state == .reserved,
                  !run.receipts.contains(where: { $0.id == receipt.id }) else { throw ControlFailure.duplicate }
            run.receipts.append(receipt)
            try run.spend.check(run.budget)
        }
    }

    /// A held confirmation or a stalled provider can outlive the owner in a
    /// second process. Poll only the sequence while idle. When it changes,
    /// check the latest locally committed head while holding the journal lock.
    /// The synchronous transaction guards remain authoritative at dispatch
    /// and commit even if the change occurs between observations.
    func observe(since previous: Int64?) async throws -> Int64 {
        try permit.check()
        let stamp = try await store.library.changeSequence()
        guard stamp != previous else { return stamp }
        await lock()
        defer { unlock() }
        try permit.check()
        let selected = saved.value.steps.flatMap { [$0.output, $0.feedback].compactMap { $0 } }.controlUnique()
        let outputs = selected.isEmpty ? [] : [ScopedSelection(selected, spaces: ControlPlan.spaces)]
        try await store.library.checkConstraints(CommitConstraints(
            current: constraints.current + [saved.ref], selections: constraints.selections + outputs,
            absent: constraints.absent))
        return stamp
    }

    /// A cross-process takeover, revocation or library edit invalidates the
    /// dispatch even if it races the confirmation panel.
    func checkDelivery(_ receipt: ControlReceipt, scope: ScopedSelection) async throws {
        await lock()
        defer { unlock() }
        try permit.check()
        guard saved.value.receipts.contains(receipt) else { throw ControlFailure.stalePreview }
        // A parallel provider may just have reported a greater charge than its
        // configured estimate. Stop any delivery still waiting at this boundary.
        try saved.value.spend.check(saved.value.budget)
        try await store.library.checkConstraints(CommitConstraints(
            current: constraints.current + [saved.ref], selections: constraints.selections + [scope],
            absent: constraints.absent))
        try permit.check()
    }

    func waiting(_ node: UUID, _ waiting: Bool) async throws {
        try await write(waiting ? "delivery.review" : "delivery.reviewed") { run in
            try run.change(node) { step in
                guard step.state == (waiting ? .running : .waitingExternal) else { throw ControlFailure.invalidRun }
                step.state = waiting ? .waitingExternal : .running
            }
        }
    }

    func settled(_ receipt: ControlReceipt) async throws {
        try await write("call." + receipt.state.rawValue, check: false) { run in
            try Self.apply(receipt, to: &run)
        }
    }

    private static func apply(_ receipt: ControlReceipt, to run: inout WorkflowRun) throws {
        guard let i = run.receipts.firstIndex(where: { $0.id == receipt.id }),
              run.receipts[i].state == .reserved, run.receipts[i].fingerprint == receipt.fingerprint,
              receipt.state != .reserved else { throw ControlFailure.wrongReceipt }
        run.receipts[i] = receipt
        if let retry = receipt.retryMS { run.retryMS = max(run.retryMS ?? retry, retry) }
    }

    /// Commit the final receipt, the actual product and the finished step as
    /// one SQLite transaction. There is no replay window between the three.
    func complete(_ node: WorkflowNode, receipt: ControlReceipt, scope: ScopedSelection,
                  product: StepProduct, repeatBody: Set<UUID>? = nil) async throws {
        try await write("step.completed", scope: scope, changes: [product.change].compactMap { $0 }) { run in
            guard receipt.state == .completed else { throw ControlFailure.wrongReceipt }
            try Self.apply(receipt, to: &run)
            try run.spend.check(run.budget)
            try run.change(node.id) { step in
                guard step.state == .running, step.attempt == receipt.attempt else { throw ControlFailure.invalidRun }
                step.state = .completed
                step.output = product.output
                step.sources = product.sources
                step.lineage = product.lineage
                step.branch = product.branch
                step.finishedMS = controlTime()
            }
            if let output = product.output { run.outputs.append(output) }
            if let body = repeatBody, let start = node.loopStart {
                for index in run.steps.indices where body.contains(run.steps[index].id) {
                    run.steps[index].reset(nextPass: true)
                    if run.steps[index].id == start {
                        run.steps[index].feedback = product.output
                        run.steps[index].feedbackInputs = product.lineage
                    }
                }
            }
        }
    }

    func failed(_ node: UUID, code: String, state: StepState) async throws {
        try await write("step." + state.rawValue, check: false) { run in
            try run.change(node) { step in
                guard !step.state.finished else { return }
                step.state = state
                step.finishedMS = controlTime()
                step.error = code
            }
        }
    }

    func finish(failure: String? = nil) async throws -> SavedRun {
        let requested = permit.reason
        return try await write("checkpoint", check: false) { run in
            for i in run.receipts.indices where run.receipts[i].state == .reserved {
                run.receipts[i].state = run.receipts[i].external ? .unknown : .failed
                run.receipts[i].error = "interrupted"
                run.receipts[i].finishedMS = controlTime()
            }
            let uncertain = Set(run.unsettled.map(\.nodeID))
            for i in run.steps.indices {
                if uncertain.contains(run.steps[i].id) { run.steps[i].state = .reconciling }
                else if !run.steps[i].state.finished, let requested {
                    run.steps[i].state = requested == .cancelled ? .cancelled : .paused
                } else if run.steps[i].state == .running {
                    run.steps[i].state = .paused
                }
            }
            let states = run.steps.map(\.state)
            if !uncertain.isEmpty { run.state = .reconciling }
            else if states.allSatisfy(\.finished) { run.state = .completed }
            else if let requested { run.state = requested }
            else if states.contains(.waitingExternal) { run.state = .waitingExternal }
            else if states.contains(.awaitingApproval) { run.state = .awaitingApproval }
            else if states.contains(.paused) { run.state = .paused }
            else { run.state = states.contains(.completed) ? .partial : .failed }
            run.error = failure ?? run.steps.compactMap(\.error).first
            run.expiresMS = nil
        }
    }
}
