import Foundation
import LifeCore
import Synchronization
import Testing
@testable import LifeAgent

@Suite("Automatic approvals · sleep boundary")
struct ControlWakeGuardTests {
    @Test func clockGapRevokesOnlyTheAutomaticPermitAndItsChildren() throws {
        let sample = Mutex((continuous: Duration.seconds(30), awake: Duration.seconds(30)))
        let wake = ControlWakeGuard(elapsed: { sample.withLock { $0 } })
        let expiry = Date.now.addingTimeInterval(60)
        let unrelated = ReviewPermit(expires: expiry)
        let parent = ReviewPermit(expires: expiry, wake: wake)
        let child = ReviewPermit(expires: expiry, parent: parent)
        try child.check()
        // Ordinary processing delays affect both clocks equally.
        sample.withLock { $0 = (.seconds(80), .seconds(80)) }
        try parent.check()
        sample.withLock { $0 = (.seconds(90), .seconds(81)) }
        #expect(throws: ReviewError.revoked) { try child.check() }
        sample.withLock { $0 = (.seconds(91), .seconds(91)) }
        #expect(throws: ReviewError.revoked) { try parent.check() }
        try unrelated.check()
    }

    @Test func sleepBeforeArmingOrWhileWaitingNeverConsumesTheCursor() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let engine = ControlScheduler(library: f.library)
        let host = ControlSchedules(scheduler: engine)
        let graph = try await f.graph([WorkflowNode(name: "Prepare", kind: .map)])
        let rule = ControlSchedule(name: "Later", workflow: graph, inputs: f.inputs, trigger: .once(atMS: 2_000))
        let saved = try await host.register(rule)
        let approval = ControlApproval(read: true, write: true)
        let old = try await host.localPreview(saved.ref)
        old.interruptForSleep()
        await #expect(throws: ControlFailure.revoked) {
            try await host.armLocal(old, approval: approval, repetitions: 1, validFor: 60)
        }
        let review = try await host.localPreview(saved.ref)
        try await host.armLocal(review, approval: approval, repetitions: 1, validFor: 60)
        #expect(try await host.tick(rule.id, atMS: 1_000) == nil)
        review.interruptForSleep()
        await #expect(throws: ControlFailure.revoked) { try await host.tick(rule.id, atMS: 2_000) }
        #expect(await host.armedIDs.isEmpty)
        #expect(try await engine.store.runs().isEmpty)
        #expect(try await engine.store.schedule(saved.ref.latest).ref == saved.ref)
        try await host.arm(saved.ref)
        let waiting = try await host.tick(rule.id, atMS: 2_000)
        #expect(waiting?.value.state == .awaitingApproval)
        #expect(waiting?.value.receipts.isEmpty == true)
    }

    @Test func inFlightLocalResultCannotCommitWithInterruptedGrant() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let review = Mutex<LocalSchedulePreview?>(nil)
        // Synthetic provider injects a power event between dispatch and reply.
        let engine = ControlScheduler(library: f.library) { _, check, _ in
            try await check()
            review.withLock { $0?.interruptForSleep() }
            return ModelReply(findings: [ModelFinding(statement: "Synthetic", citations: [1])], toolCalls: [],
                              usage: ModelUsage(inputTokens: 5, outputTokens: 3, estimated: false,
                                                costUSD: 0, costEstimated: false), receipt: Data("synthetic".utf8))
        }
        let worker = AgentDefinition(name: "Reader", role: "Read", task: "Review", profile: .init(provider: .apple))
        let graph = try await f.graph([WorkflowNode(name: "Review", agentID: worker.id)], agents: [worker])
        let host = ControlSchedules(scheduler: engine)
        let rule = ControlSchedule(name: "Once", workflow: graph, inputs: f.inputs, trigger: .once(atMS: 1_000))
        let saved = try await host.register(rule)
        let plan = try await host.localPreview(saved.ref)
        review.withLock { $0 = plan }
        try await host.armLocal(plan, approval: .init(read: true, write: true), repetitions: 1, validFor: 60)
        let outcome = try await host.tick(rule.id, atMS: 1_000)
        let result = try #require(outcome)
        #expect(result.value.state == .paused)
        #expect(result.value.outputs.isEmpty)
        #expect(result.value.receipts.map(\.state) == [.failed])
        #expect(await host.armedIDs.isEmpty)
        #expect(try await host.tick(rule.id, atMS: 2_000) == nil)
        #expect(try await engine.store.runs().count == 1)
    }
}
