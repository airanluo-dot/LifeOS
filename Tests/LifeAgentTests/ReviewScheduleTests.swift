import Foundation
import LifeAgent
import LifeCore
import Testing

@Suite("Foreground scheduling requires fresh approval")
struct ReviewScheduleTests {
    @Test func coalescedMissedIntervalsProduceOneWaitingRun() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let scheduler = ReviewSchedule(library: f.library)
        let rule = try await scheduler.register(
            inputs: f.inputs, trigger: .interval(nextMS: 1_000, periodMS: 1_000, missed: .coalesce), maxBytes: 128)
        #expect(try await scheduler.poll(atMS: 4_100) == nil)
        try await scheduler.arm(rule.ref)
        #expect(try await scheduler.poll(atMS: 999) == nil)
        let first = try #require(try await scheduler.poll(atMS: 4_100))
        #expect(first.inputs == f.inputs)
        #expect(try await scheduler.poll(atMS: 7_100) == nil)
        let waiting = try await f.library.read(Reference(library: f.library.id, object: first.id))
        #expect(waiting.content.fields["state"] == "awaitingApproval")
        #expect(try await f.library.list(kind: "artifact").isEmpty)
        let advanced = try await f.library.latest(rule.ref)
        #expect(advanced.content.fields["elapsedIntervals"] == "4")
        let trigger = try JSONDecoder().decode(ReviewTrigger.self, from: #require(advanced.content.payload))
        #expect(trigger == .interval(nextMS: 5_000, periodMS: 1_000, missed: .coalesce))
        let result = try await scheduler.approve(first, read: true, draft: true, send: false)
        #expect(result.artifact.content.links == f.inputs)
        #expect(try await scheduler.poll(atMS: 4_999) == nil)
        let second = try #require(try await scheduler.poll(atMS: 5_000))
        #expect(second.id != first.id)
        try await scheduler.disarm()
        #expect(try await scheduler.poll(atMS: 8_000) == nil)
        await #expect(throws: ReviewError.approvalRequired) {
            try await scheduler.approve(second, read: true, draft: true, send: false)
        }
        #expect(try await f.library.list(kind: "artifact").count == 1)
    }

    @Test func skippedMissesDoNotBackfillAndNewSessionIsDisarmed() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let scheduler = ReviewSchedule(library: f.library)
        let rule = try await scheduler.register(
            inputs: f.inputs, trigger: .interval(nextMS: 100, periodMS: 50, missed: .skip), maxBytes: 128)
        try await scheduler.arm(rule.ref)
        #expect(try await scheduler.poll(atMS: 249) == nil)
        #expect(try await f.library.list(kind: "run").isEmpty)
        let restarted = ReviewSchedule(library: f.library)
        #expect(try await restarted.poll(atMS: 250) == nil)
        await #expect(throws: ReviewError.approvalRequired) { try await restarted.arm(rule.ref) }
        try await restarted.arm(f.library.latest(rule.ref).ref)
        let request = try #require(try await restarted.poll(atMS: 250))
        #expect(request.inputs == f.inputs)
        await #expect(throws: ReviewError.approvalRequired) { try await scheduler.poll(atMS: 250) }
        #expect(try await f.library.list(kind: "run").count == 1)
        try await restarted.disarm()
    }

    @Test func editsRequirePreviewAndNeverPropagateFragmentAccessToTheParent() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let scheduler = ReviewSchedule(library: f.library)
        await #expect(throws: ReviewError.invalidScope) {
            try await scheduler.register(inputs: f.inputs, trigger: .editedSources, maxBytes: 128)
        }
        let rule = try await scheduler.register(inputs: [f.claim.ref], trigger: .editedSources, maxBytes: 128)
        try await scheduler.arm(rule.ref)
        #expect(try await scheduler.poll() == nil)
        let changed = try await f.library.commit([
            .revise(base: f.claim.ref, content: Content(title: "Changed", text: "周六复习"))
        ], reason: "edit")[0]
        let request = try #require(try await scheduler.poll())
        #expect(request.inputs == [changed.ref])
        #expect(try await f.library.list(kind: "artifact").isEmpty)
        await #expect(throws: ReviewError.approvalDeclined) {
            try await scheduler.approve(request, read: false, draft: false, send: false)
        }
        #expect(try await scheduler.poll() == nil)
        try await f.library.commit([
            .revise(base: changed.ref, content: Content(title: "Generated", text: "Do this again"))
        ], author: "agent.local", reason: "synthetic loop")
        await #expect(throws: ReviewError.inaccessible) { try await scheduler.poll() }
        #expect(try await f.library.list(kind: "run").count == 1)
    }

    @Test func oneCursorAcrossCompetingWindowsAndNoReplayOnRestore() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let one = ReviewSchedule(library: f.library), two = ReviewSchedule(library: f.library)
        let rule = try await one.register(
            inputs: f.inputs, trigger: .interval(nextMS: 10, periodMS: 10, missed: .coalesce), maxBytes: 128)
        try await one.arm(rule.ref)
        try await two.arm(rule.ref)
        async let a = try? one.poll(atMS: 10)
        async let b = try? two.poll(atMS: 10)
        let requests = await [a, b].compactMap { $0 }
        #expect(requests.count == 1)
        #expect(try await f.library.list(kind: "run").count == 1)
        let dir = f.directory.appendingPathComponent("archive")
        try await f.library.export(to: dir)
        let clean = try await Library.restore(from: dir, to: f.directory.appendingPathComponent("clean.sqlite"))
        let restored = ReviewSchedule(library: clean)
        #expect(try await restored.poll(atMS: 50) == nil)
        let current = try await clean.latest(rule.ref)
        await #expect(throws: ReviewError.busy) { try await restored.arm(current.ref) }
        let old = try #require(requests.first)
        let prior = try await clean.read(Reference(library: clean.id, object: old.id))
        try await ReviewEngine(library: clean).pauseInterrupted(prior.ref)
        try await restored.arm(current.ref)
        let fresh = try #require(try await restored.poll(atMS: 50))
        #expect(fresh.id != old.id)
        #expect(try await clean.list(kind: "artifact").isEmpty)
    }
}
