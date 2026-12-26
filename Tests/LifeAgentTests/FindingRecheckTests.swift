import Foundation
import LifeAgent
import LifeCore
import Testing

@Suite("Incremental finding review")
struct FindingRecheckTests {
    @Test func recheckOnlyAffectedStatementWithoutFallingBackToTheFirstRepeatedSentence() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let engine = ReviewEngine(library: f.library)
        let request = try await engine.prepare(inputs: f.inputs)
        let draft = try await engine.approve(request, read: true, draft: true, send: false).artifact
        let duration = try #require(draft.content.fragments.first { $0.quote.contains("长期承诺") })
        let schedule = try #require(draft.content.fragments.first { $0.quote.contains("时间安排") })
        let old = f.audio.content.fragments[1], earlier = f.audio.content.fragments[0]
        let corrected = Fragment(id: old.id, quote: "先试两周，再决定", anchor: old.anchor)
        var changed = f.audio.content
        changed.fragments = [corrected, earlier]
        let revised = try await f.library.commit([.revise(base: f.audio.ref, content: changed)], reason: "correct")[0]
        let difference = try await f.library.compare(f.audio.ref, revised.ref)
        let affected = try FindingIndex.affected(in: draft, by: difference)
        #expect(affected.contains(draft.ref(duration.id)))
        #expect(!affected.contains(draft.ref(schedule.id)))
        let plan = try await FindingRecheck.preview(draft.ref(duration.id), in: f.library)
        #expect(plan.historicalInputs == [f.inputs[0], f.claim.ref, draft.ref(duration.id)])
        #expect(plan.sources.first?.status == .changed)
        #expect(plan.sources.first?.candidates == [revised.ref(corrected.id)])
        #expect(throws: ReviewError.approvalRequired) { try plan.proposedInputs(confirming: [:]) }
        #expect(throws: ReviewError.invalidScope) {
            try plan.proposedInputs(confirming: [f.inputs[0]: revised.ref(earlier.id)])
        }
        #expect(throws: ReviewError.invalidScope) {
            try plan.proposedInputs(confirming: [f.inputs[0]: revised.ref])
        }
        let proposal = try plan.proposedInputs(confirming: [f.inputs[0]: revised.ref(corrected.id)])
        #expect(proposal == [revised.ref(corrected.id), f.claim.ref, draft.ref(duration.id)])
        let fresh = try await engine.prepare(inputs: proposal)
        let result = try await engine.approve(fresh, read: true, draft: true, send: false)
        #expect(result.artifact.content.links == proposal)
        #expect(!result.artifact.content.text.contains("周三晚复习"))
        #expect(try await f.library.read(draft.ref) == draft)
        #expect(try await f.library.read(f.inputs[0]) == f.audio)
    }

    @Test func reorderKeepingAnchorAndQuoteIsOnlyAnAdvisoryMatch() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let engine = ReviewEngine(library: f.library)
        let request = try await engine.prepare(inputs: f.inputs)
        let draft = try await engine.approve(request, read: true, draft: true, send: false).artifact
        let duration = try #require(draft.content.fragments.first { $0.quote.contains("长期承诺") })
        var changed = f.audio.content
        changed.fragments.reverse()
        let revised = try await f.library.commit([.revise(base: f.audio.ref, content: changed)], reason: "reorder")[0]
        let difference = try await f.library.compare(f.audio.ref, revised.ref)
        #expect(try FindingIndex.affected(in: draft, by: difference).isEmpty)
        let plan = try await FindingRecheck.preview(draft.ref(duration.id), in: f.library)
        #expect(plan.sources.first?.status == .reliable)
        #expect(plan.historicalInputs.first == f.inputs.first)
        #expect(try plan.proposedInputs(confirming: [:]).first == revised.ref(changed.fragments[0].id))
        changed.fields["memory"] = "excluded"
        try await f.library.commit([.revise(base: revised.ref, content: changed)], reason: "withdraw")
        await #expect(throws: ReviewError.inaccessible) {
            try await FindingRecheck.preview(draft.ref(duration.id), in: f.library)
        }
    }
}
