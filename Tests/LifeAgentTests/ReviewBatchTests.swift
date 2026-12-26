import Foundation
import LifeCore
import LifeAgent
import Testing

private actor WorkerProbe: LocalReviewModel {
    nonisolated let name = "Synthetic review worker"
    nonisolated let maxInputBytes = 512
    private(set) var calls = [[String]]()
    private(set) var peak = 0
    private var active = 0
    private var hold: Bool
    private let fail: Bool

    init(holding: Bool = false, fail: Bool = false) {
        self.hold = holding
        self.fail = fail
    }

    func unblock() { hold = false }

    func waitForFirst() async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(5))
        while calls.isEmpty && .now < end { try await Task.sleep(for: .milliseconds(2)) }
        try #require(!calls.isEmpty)
    }

    func assess(_ inputs: [ReviewInput]) async throws -> [ModelFinding] {
        calls.append(inputs.map(\.text))
        active += 1
        defer { active -= 1 }
        peak = max(peak, active)
        if fail { throw ReviewError.unavailable }
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while hold && .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        return [ModelFinding(statement: "Compare the selected quote.", citations: [1])]
    }
}

@Suite("Bounded local review plans")
struct ReviewBatchTests {
    private func worker(_ f: ReviewFixture, _ model: WorkerProbe, id: UUID = UUID()) -> ReviewWorker {
        ReviewWorker(id: id, role: "Check sources", allowed: Set(f.inputs), model: model)
    }

    private func progress(_ task: Record) throws -> [StepProgress] {
        try JSONDecoder().decode([StepProgress].self, from: #require(task.content.payload))
    }

    @Test func independentWorkersOverlapAndDependenciesDoNotExpandScope() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let a = WorkerProbe(holding: true), b = WorkerProbe(holding: true)
        let left = worker(f, a), right = worker(f, b)
        let batch = try ReviewBatch(library: f.library, workers: [left, right])
        let first = ReviewStep(workerID: left.id, inputs: [f.inputs[0]], maxBytes: 100)
        let sameWorker = ReviewStep(workerID: left.id, inputs: [f.inputs[1]], maxBytes: 100)
        let second = ReviewStep(workerID: right.id, inputs: [f.inputs[1]], maxBytes: 100)
        let last = ReviewStep(workerID: right.id, inputs: [f.inputs[0]], after: [first.id, second.id], maxBytes: 100)
        let ticket = try await batch.prepare(steps: [last, first, sameWorker, second], maxBytes: 400, parallelism: 4)
        #expect(await a.calls.isEmpty)
        let job = Task { try await batch.approve(ticket, read: true, draft: true, send: false) }
        try await a.waitForFirst()
        try await b.waitForFirst()
        #expect(await a.calls == [["先试两周"]])
        #expect(await b.calls == [["周三晚复习"]])
        await a.unblock()
        await b.unblock()
        let task = try await job.value
        #expect(task.content.fields["state"] == "completed")
        #expect(task.content.fields["chargedBytes"] == "400")
        #expect(await a.peak == 1)
        #expect(await b.peak == 1)
        #expect(await a.calls == [["先试两周"], ["周三晚复习"]])
        #expect(await b.calls == [["周三晚复习"], ["先试两周"]])
        let rows = try progress(task)
        for row in rows {
            let run = try await f.library.read(row.run)
            #expect(run.content.fields["agentID"] == row.step.workerID.uuidString)
            #expect(run.content.fields["parentID"] == task.id.uuidString)
            #expect(run.content.fields["state"] == "completed")
        }
        #expect(try await f.library.list(kind: "artifact").count == 4)
        await #expect(throws: ReviewError.approvalRequired) {
            try await batch.approve(ticket, read: true, draft: true, send: false)
        }
    }

    @Test func rejectCyclesOverspendAndIneligibleInputsBeforeWriting() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let w = worker(f, WorkerProbe())
        let batch = try ReviewBatch(library: f.library, workers: [w])
        let x = UUID(), y = UUID()
        let first = ReviewStep(id: x, workerID: w.id, inputs: [f.inputs[0]], after: [y], maxBytes: 64)
        let second = ReviewStep(id: y, workerID: w.id, inputs: [f.inputs[1]], after: [x], maxBytes: 64)
        await #expect(throws: ReviewError.invalidScope) {
            try await batch.prepare(steps: [first, second], maxBytes: 128)
        }
        let bad = ReviewStep(workerID: w.id, inputs: [f.secret.ref], maxBytes: 64)
        await #expect(throws: ReviewError.invalidScope) {
            try await batch.prepare(steps: [bad], maxBytes: 64)
        }
        let step = ReviewStep(workerID: w.id, inputs: [f.inputs[0]], maxBytes: 100)
        await #expect(throws: ReviewError.overBudget) {
            try await batch.prepare(steps: [step], maxBytes: 99)
        }
        #expect(try await f.library.list(kind: "run").isEmpty)
    }

    @Test func failureBlocksDependentAndRetrySkipsCompletedWork() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let a = WorkerProbe(), b = WorkerProbe(fail: true)
        let left = worker(f, a), right = worker(f, b)
        let batch = try ReviewBatch(library: f.library, workers: [left, right])
        let ok = ReviewStep(workerID: left.id, inputs: [f.inputs[0]], maxBytes: 100)
        let bad = ReviewStep(workerID: right.id, inputs: [f.inputs[1]], maxBytes: 100)
        let blocked = ReviewStep(workerID: left.id, inputs: [f.inputs[1]], after: [bad.id], maxBytes: 100)
        let ticket = try await batch.prepare(steps: [ok, bad, blocked], maxBytes: 400)
        let result = try await batch.approve(ticket, read: true, draft: true, send: false)
        #expect(result.content.fields["state"] == "partial")
        #expect(try progress(result).map(\.state) == [.completed, .failed, .cancelled])
        #expect(await a.calls.count == 1)
        let replacement = worker(f, WorkerProbe(), id: right.id)
        let retry = try ReviewBatch(library: f.library, workers: [left, replacement])
        let consent = try await retry.prepareRetry(result.ref)
        #expect(consent.steps.map(\.step.id) == [bad.id, blocked.id])
        #expect(consent.maxBytes == 200)
        #expect(await a.calls.count == 1)
        let complete = try await retry.approve(consent, read: true, draft: true, send: false)
        #expect(complete.content.fields["state"] == "completed")
        #expect(await a.calls == [["先试两周"], ["周三晚复习"]])
        #expect(try await f.library.list(kind: "artifact").count == 3)
        await #expect(throws: ReviewError.invalidScope) { try await retry.prepareRetry(result.ref) }
        let latest = try await f.library.latest(result.ref)
        await #expect(throws: ReviewError.invalidScope) { try await retry.prepareRetry(latest.ref) }
    }

    @Test func pauseRevokesActiveAndQueuedStepsAndPreservesCeiling() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let model = WorkerProbe(holding: true), w = worker(f, model)
        let batch = try ReviewBatch(library: f.library, workers: [w])
        let first = ReviewStep(workerID: w.id, inputs: [f.inputs[0]], maxBytes: 100)
        let next = ReviewStep(workerID: w.id, inputs: [f.inputs[1]], after: [first.id], maxBytes: 100)
        let ticket = try await batch.prepare(steps: [first, next], maxBytes: 200)
        let job = Task { try await batch.approve(ticket, read: true, draft: true, send: false) }
        try await model.waitForFirst()
        try await batch.stop(id: ticket.id, pause: true)
        let paused = try await job.value
        #expect(paused.content.fields["state"] == "paused")
        #expect(paused.content.fields["chargedBytes"] == "100")
        #expect(await model.calls.count == 1)
        #expect(try await f.library.list(kind: "artifact").isEmpty)
        await #expect(throws: ReviewError.overBudget) { try await batch.prepareRetry(paused.ref) }
    }

    @Test func cleanRestoreDoesNotInheritBatchAuthority() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let model = WorkerProbe(), w = worker(f, model)
        let batch = try ReviewBatch(library: f.library, workers: [w])
        let input = ReviewStep(workerID: w.id, inputs: f.inputs, maxBytes: 100)
        let ticket = try await batch.prepare(steps: [input], maxBytes: 100)
        let archived = try await f.library.read(Reference(library: f.library.id, object: ticket.id))
        let archive = f.directory.appendingPathComponent("batch-backup")
        try await f.library.export(to: archive)
        let restored = try await Library.restore(from: archive, to: f.directory.appendingPathComponent("restored.sqlite"))
        let recovery = try ReviewBatch(library: restored, workers: [w])
        await #expect(throws: ReviewError.approvalRequired) {
            try await recovery.approve(ticket, read: true, draft: true, send: false)
        }
        let paused = try await recovery.recoverInterrupted(archived.ref)
        #expect(paused.content.fields["state"] == "paused")
        let newApproval = try await recovery.prepareRetry(paused.ref)
        #expect(newApproval.id != ticket.id)
        #expect(await model.calls.isEmpty)
        let denied = try await recovery.approve(newApproval, read: true, draft: true, send: true)
        #expect(denied.content.fields["state"] == "cancelled")
        #expect(await model.calls.isEmpty)
        #expect(try await restored.list(kind: "artifact").isEmpty)
    }
}
