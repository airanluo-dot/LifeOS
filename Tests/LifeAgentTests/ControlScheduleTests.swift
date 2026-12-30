import Foundation
import LifeCore
import Testing
@testable import LifeAgent

@Suite("Time and event triggers in an open library")
struct ControlScheduleTests {
    private func graph(_ f: ReviewFixture) async throws -> Reference {
        try await f.graph([WorkflowNode(name: "Prepare", kind: .map, transform: .firstLine)])
    }

    @Test func twoConnectionsIssueAtMostOneRequestPerDueTime() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let first = ControlScheduler(library: f.library)
        let db = try Library(at: f.directory.appendingPathComponent("library.sqlite"))
        let second = ControlScheduler(library: db)
        let a = ControlSchedules(scheduler: first), b = ControlSchedules(scheduler: second)
        let rule = ControlSchedule(name: "Once", workflow: try await graph(f), inputs: f.inputs, trigger: .once(atMS: 2_000))
        let saved = try await a.register(rule)
        #expect(try await a.tick(rule.id, atMS: 2_000) == nil)
        try await a.arm(saved.ref)
        try await b.arm(saved.ref)
        #expect(try await a.tick(rule.id, atMS: 1_999) == nil)
        async let x = try? a.tick(rule.id, atMS: 2_000)
        async let y = try? b.tick(rule.id, atMS: 2_000)
        let outcomes = await [x, y].compactMap { $0 }
        #expect(outcomes.count == 1)
        #expect(outcomes.first?.value.state == .awaitingApproval)
        let advanced = try await first.store.schedule(saved.ref.latest)
        #expect(!advanced.value.enabled)
        #expect(advanced.value.lastRun == outcomes.first?.ref)
        #expect(try await second.store.runs().count == 1)
        await #expect(throws: ControlFailure.stalePreview) { try await a.arm(saved.ref) }
        #expect(try await db.check().issueCount == 0)
    }

    @Test func autoGrantRunsLocallyWithBoundedRepetitionsAndNoReplay() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let engine = ControlScheduler(library: f.library)
        let host = ControlSchedules(scheduler: engine)
        let rule = ControlSchedule(name: "Intervals", workflow: try await graph(f), inputs: f.inputs,
                                   trigger: .interval(nextMS: 1_000, periodMS: 2_000, missed: .coalesce))
        let saved = try await host.register(rule)
        let review = try await host.localPreview(saved.ref)
        let grant = ControlApproval(read: true, write: true)
        try await host.armLocal(review, approval: grant, repetitions: 2, validFor: 120)
        let first = try await host.tick(rule.id, atMS: 6_000)
        #expect(first?.value.state == .completed)
        let advanced = try await engine.store.schedule(saved.ref.latest)
        #expect(advanced.value.skipped == 2)
        #expect(advanced.value.trigger.nextMS == 7_000)
        #expect(try await host.tick(rule.id, atMS: 6_000) == nil)
        let second = try await host.tick(rule.id, atMS: 7_000)
        #expect(second?.value.state == .completed)
        #expect(first?.id != second?.id)
        #expect(try await host.tick(rule.id, atMS: 9_000) == nil)
        #expect(await host.armedIDs.isEmpty)
        let restart = ControlSchedules(scheduler: engine)
        #expect(try await restart.tick(rule.id, atMS: 11_000) == nil)
        await #expect(throws: ControlFailure.approvalRequired) {
            try await restart.armLocal(review, approval: grant, repetitions: 2, validFor: 120)
        }
        #expect(try await engine.store.runs().count == 2)
    }

    @Test func skipMissedAndHoldWhileAnEarlierRunNeedsAttention() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let engine = ControlScheduler(library: f.library)
        let host = ControlSchedules(scheduler: engine)
        let rule = ControlSchedule(name: "Skip", workflow: try await graph(f), inputs: f.inputs,
                                   trigger: .interval(nextMS: 1_000, periodMS: 1_000, missed: .skip))
        let saved = try await host.register(rule)
        try await host.arm(saved.ref)
        #expect(try await host.tick(rule.id, atMS: 3_500) == nil)
        #expect(try await engine.store.schedule(saved.ref.latest).value.skipped == 3)
        let first = try await host.tick(rule.id, atMS: 4_050)
        let run = try #require(first)
        #expect(try await host.tick(rule.id, atMS: 5_000) == nil)
        try await engine.cancelInactive(run.ref)
        #expect(try await host.tick(rule.id, atMS: 5_050) != nil)
        let current = try await engine.store.schedule(saved.ref.latest)
        let retired = try await host.retire(current.ref)
        #expect(!retired.value.enabled)
        #expect(await host.armedIDs.isEmpty)
    }

    @Test func wholeSourceChangesNeedFreshHumanReviewAndNeverWidenAFragment() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let engine = ControlScheduler(library: f.library)
        let host = ControlSchedules(scheduler: engine)
        let workflow = try await graph(f)
        let bad = ControlSchedule(name: "Fragment", workflow: workflow, inputs: f.inputs, trigger: .editedSources)
        await #expect(throws: ControlFailure.invalidDefinition) { try await host.register(bad) }
        let rule = ControlSchedule(name: "Event", workflow: workflow, inputs: [f.claim.ref], trigger: .editedSources)
        let saved = try await host.register(rule)
        await #expect(throws: ControlFailure.invalidScope) { try await host.localPreview(saved.ref) }
        try await host.arm(saved.ref)
        #expect(try await host.tick(rule.id) == nil)
        let new = try await f.library.commit([
            .revise(base: f.claim.ref, content: Content(title: "Next", text: "New item"))
        ], reason: "edit")[0]
        let triggered = try await host.tick(rule.id)
        #expect(triggered?.value.inputs == [new.ref])
        #expect(triggered?.value.state == .awaitingApproval)
        #expect(triggered?.value.receipts.isEmpty == true)
        #expect(try await host.tick(rule.id) == nil)
        #expect(try await f.library.read(f.claim.ref) == f.claim)
    }

    @Test func networkTransitionsCanQueueButCannotAuthorizeAModel() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let engine = ControlScheduler(library: f.library)
        let host = ControlSchedules(scheduler: engine)
        let graph = try await f.study(.init(provider: .lmStudio, model: "example"))
        let rule = ControlSchedule(name: "Network", workflow: graph, inputs: f.inputs, trigger: .networkRestored)
        let saved = try await host.register(rule)
        try await host.arm(saved.ref)
        #expect(try await host.tick(rule.id) == nil)
        let triggered = try await host.tick(rule.id, networkRestored: true)
        #expect(triggered?.value.state == .awaitingApproval)
        #expect(try await host.tick(rule.id, networkRestored: true) == nil)
        let timer = ControlSchedule(name: "Local service", workflow: graph, inputs: f.inputs, trigger: .once(atMS: 0))
        let once = try await host.register(timer)
        await #expect(throws: ControlFailure.invalidScope) { try await host.localPreview(once.ref) }
    }
}
