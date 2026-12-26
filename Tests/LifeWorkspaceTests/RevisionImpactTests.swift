import Foundation
import LifeAgent
import LifeCore
import Testing
@testable import LifeWorkspace

@MainActor
@Test func aSingleFindingUsesOnlyItsOwnSourcesAndRejectsStaleDecisions() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let shelf = LibraryShelf(root: folder)
    let session = try await shelf.create(name: "Findings", sample: true)
    let window = Workspace(shelf: shelf)
    window.activate(session)
    let store = session.store
    let items = try await store.list()
    let audio = try #require(items.first { $0.kind == "audio" })
    let pdf = try #require(items.first { $0.kind == "pdf" })
    let claim = try #require(items.first { $0.kind == "claim" })
    let second = audio.ref(audio.content.fragments[1].id)
    let page = pdf.ref(pdf.content.fragments[0].id)
    let selection = [second, page, claim.ref]
    window.collect(selection)
    try await window.review.prepare(selection, in: session, using: .sources)
    let report = try await window.review.approve(read: true, draft: true).artifact
    let duration = try #require(report.content.fragments.first { $0.quote.contains("长期承诺") })
    let schedule = try #require(report.content.fragments.first { $0.quote.contains("时间安排") })
    let finding = report.ref(duration.id)
    var revised = Array(audio.content.fragments.compactMap(Cue.init).reversed())
    revised[0].text = "试行两周，之后再决定"
    try await window.updateTranscript(revised, of: audio, reason: "Remove ambiguity")
    let current = try await store.latest(second)
    let updated = current.ref(revised[0].id)
    let analysis = try await InspectionRequest(ref: current.ref, pane: .verification, generation: 0).load(in: store)
    let impact = try #require(analysis.revisionImpact)
    #expect(impact.dependents.contains(claim.ref))
    #expect(impact.findings.contains(finding))
    #expect(!impact.findings.contains(report.ref(schedule.id)))
    let preview = try await FindingReview.load(finding, from: store)
    #expect(preview.plan.historicalInputs == [second, claim.ref, finding])
    #expect(preview.excerpts[updated]?.text == revised[0].text)
    #expect(preview.locations[updated]?.contains("1:15") == true)
    await #expect(throws: ReviewError.approvalRequired) {
        try await preview.currentInputs(decisions: [:])
    }
    let decisions = [second: updated]
    let inputs = try await preview.currentInputs(decisions: decisions)
    #expect(inputs == [updated, claim.ref, finding])
    #expect(!inputs.contains(page))
    #expect(window.selection == selection)
    #expect(try await store.read(report.ref) == report)
    revised[0].text = "又一次修订"
    try await window.updateTranscript(revised, of: current, reason: "Newer evidence")
    await #expect(throws: WorkspaceError.stale) {
        try await preview.currentInputs(decisions: decisions)
    }
}

@MainActor
@Test func dateFiltersRespectKnowledgeAndValidityAndOverviewDoesNotClearTheBasket() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let shelf = LibraryShelf(root: folder)
    let session = try await shelf.create(name: "Dates")
    let window = Workspace(shelf: shelf)
    window.activate(session)
    let now = Int64(Date.now.timeIntervalSince1970 * 1_000)
    let records = try await session.store.commit([
        .create(kind: "decision", content: Content(title: "A", validFromMS: 100, validUntilMS: 200)),
        .create(kind: "decision", content: Content(title: "B", validFromMS: 200, knownMS: now + 86_400_000))
    ], reason: "Historical decisions")
    window.changeDestination(.timeline)
    window.context.validOn = Int64(200).instant
    let valid = try await window.query.page(from: session.store)
    #expect(valid.rows.map(\.id) == [records[1].ref])
    window.context.historicalCutoff = (now + 60_000).instant
    #expect(try await window.query.page(from: session.store).rows.isEmpty)
    window.context.validOn = Int64(199).instant
    let known = try await window.query.page(from: session.store)
    #expect(known.rows.map(\.id) == [records[0].ref])
    try await window.visit(records[0].ref, reason: "Event")
    window.collect([records[0].ref])
    window.changeDestination(.overview)
    #expect(window.focus == nil)
    #expect(window.context.canNavigateBack)
    window.back()
    #expect(window.focus == records[0].ref)
    #expect(window.context.destination == .timeline)
    #expect(window.selection == [records[0].ref])
    window.localOrder = records.map(\.ref).reversed()
    window.context.listSelection = Set(records.map(\.ref))
    #expect(window.activeSelection == [records[1].ref, records[0].ref])
}

@MainActor
@Test func aRestrictionAppliedAfterCollectionStillBlocksTheOldPin() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let shelf = LibraryShelf(root: folder)
    let session = try await shelf.create(name: "Control")
    let window = Workspace(shelf: shelf)
    window.activate(session)
    let item = try await window.write(.create(kind: "claim", content: Content(title: "A", text: "B")), reason: "Save")
    window.collect([item.ref])
    let excluded = try await window.write(MemoryAction.exclude.apply(to: item), reason: "Exclude")
    await #expect(throws: WorkspaceError.disallowed) {
        try await window.review.prepare(window.selection, in: session, using: .sources)
    }
    let frozen = try await window.write(MemoryAction.lock.apply(to: excluded), reason: "Lock")
    await #expect(throws: LibraryError.locked) {
        try await window.write(MemoryAction.include.apply(to: frozen), reason: "Try to change locked record")
    }
    let unlocked = try await window.write(MemoryAction.unlock.apply(to: frozen), reason: "Unlock")
    #expect(unlocked.content.fields["memory"] == "excluded")
    #expect(window.selection == [item.ref])
    #expect(try await session.store.read(item.ref) == item)
}
