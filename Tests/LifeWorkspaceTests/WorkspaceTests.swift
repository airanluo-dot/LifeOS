import Foundation
import LifeAgent
import LifeCore
import Testing
@testable import LifeWorkspace

private func scratch() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    return folder
}

@MainActor
@Test func windowWorkflowPreservesTheSecondOccurrenceAndPhysicalCopy() async throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let shelf = LibraryShelf(root: root)
    let workspace = Workspace(shelf: shelf)
    await workspace.start()
    let library = try await shelf.create(name: "Synthetic", sample: true)
    workspace.activate(library)
    let store = library.store
    let items = try await store.list()
    let audio = try #require(items.first { $0.kind == "audio" })
    let pdf = try #require(items.first { $0.kind == "pdf" })
    let claim = try #require(items.first { $0.kind == "claim" })
    let privateNote = try #require(items.first { $0.space == .restricted })
    let second = audio.ref(audio.content.fragments[1].id)
    let page = pdf.ref(pdf.content.fragments[0].id)
    try await workspace.visit(claim.ref, reason: "claim")
    try await workspace.visit(second, reason: "cites")
    workspace.context.rememberPosition(scroll: 137, zoom: 1.5)
    try await workspace.save(Capture(.bookmark, from: workspace.context), title: "Second", note: "75–80")
    try await workspace.save(Capture(.trail, from: workspace.context), title: "Why", note: "")
    workspace.collect([second])
    workspace.changeDestination(.timeline)
    try await workspace.visit(page, reason: "PDF")
    workspace.collect([page])
    workspace.changeDestination(.claims)
    workspace.collect([claim.ref, privateNote.ref])
    do {
        try await workspace.review.prepare(workspace.selection, in: library, using: .sources)
        Issue.record("A private note must not be offered for approval")
    } catch WorkspaceError.disallowed {}
    workspace.context.basket.remove(privateNote.ref)
    let chosen = [second, page, claim.ref]
    #expect(workspace.selection == chosen)
    try await workspace.save(Capture(.selection, from: workspace.context), title: "Review", note: "Selected evidence")
    try await workspace.review.prepare(chosen, in: library, using: .sources)
    #expect(workspace.review.excerpts.map(\.ref) == chosen)
    #expect(workspace.review.excerpts[0].text == "先试两周")
    #expect(workspace.review.excerpts[1].text == "周三晚复习")
    let result = try await workspace.review.approve(read: true, draft: true)
    #expect(result.artifact.content.links == chosen)
    #expect(result.run.content.fields["externalCalls"] == "0")
    #expect(result.artifact.content.text.contains("试行"))
    #expect(!result.artifact.content.text.contains(privateNote.content.text))
    let decision = try await workspace.write(.create(kind: "decision", content: Content(
        title: "调整", text: "从下周起改为周六"
    )), reason: "Change")
    try await workspace.relate(decision.ref, to: claim.ref, type: "updates", note: "Later decision")
    var revised = Array(audio.content.fragments.compactMap(Cue.init).reversed())
    revised[0].text = "先试两周，再确认"
    try await workspace.updateTranscript(revised, of: audio, reason: "Correction")
    try await workspace.visit(second, reason: "Cited location")
    let loaded = try await store.read(second)
    #expect(loaded.fragment(second)?.location == "1:15 – 1:20")
    #expect(loaded.fragment(second)?.quote == "先试两周")
    #expect(loaded.revision != (try await store.latest(second)).revision)

    let archive = root.appendingPathComponent("Archive")
    try await store.export(to: archive)
    let preview = try await FileAccess.previewArchive(archive)
    #expect(preview.library == store.id)
    let copy = try await shelf.create(name: "Restored", restoring: archive)
    try await copy.store.rebuild()
    #expect(copy.location.id != library.location.id)
    #expect(copy.store.id == store.id)
    let migrated = try await copy.store.read(result.artifact.ref)
    #expect(migrated == result.artifact)
    let migratedItems = try await copy.store.list()
    let savedSelection = try #require(migratedItems.first { $0.kind == "selection" })
    let savedTrail = try #require(migratedItems.first { $0.kind == "trail" })
    let savedBookmark = try #require(migratedItems.first { $0.kind == "bookmark" })
    let snapshot = try CollectionState(restoring: savedSelection.content)
    #expect(snapshot.items == chosen)
    #expect(snapshot.excluded == [privateNote.ref])
    workspace.activate(copy)
    try await workspace.replay(savedTrail)
    #expect(workspace.focus == second)
    #expect(workspace.context.navigation.current?.scroll == 137)
    workspace.back()
    #expect(workspace.focus == claim.ref)
    try await workspace.replay(savedBookmark)
    #expect(workspace.focus == second)
    workspace.receive(second.url)
    if case .chooseCopy(let ref, let candidates) = workspace.prompt?.content {
        #expect(ref == second)
        #expect(Set(candidates) == [copy.location.id, library.location.id])
    } else { Issue.record("Opening a link must not silently choose a library copy") }
}

@MainActor
@Test func twoWindowsPreserveHistoryAndRejectStaleWrites() async throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let shelf = LibraryShelf(root: root)
    let session = try await shelf.create(name: "Synthetic")
    let first = Workspace(shelf: shelf)
    let second = Workspace(shelf: shelf)
    first.activate(session)
    second.activate(try await shelf.reopen(session.location.id))
    #expect(first.session === second.session)
    let base = try await first.write(.create(kind: "note", content: Content(title: "Main", text: "A")), reason: "A")
    try await second.visit(base.ref, reason: "Inspect")
    let revised = try await first.write(.revise(base: base.ref, content: Content(title: "Main", text: "B")), reason: "B")
    do {
        try await second.write(.revise(base: base.ref, content: Content(title: "Main", text: "C")), reason: "C")
        Issue.record("A stale window overwrote a newer revision")
    } catch LibraryError.conflict {}
    #expect(second.focus == base.ref)
    #expect(first.focus == revised.ref)
    first.back()
    let other = try await first.write(.create(kind: "note", content: Content(title: "Other")), reason: "Other")
    first.back()
    #expect(first.context.navigation.branches.map(\.ref) == [revised.ref, other.ref])
    first.forward(branch: 0)
    #expect(first.focus == revised.ref)
    let snapshot = first.context
    try await shelf.windows.save(snapshot, window: first.window, revision: 100)
    try await shelf.windows.save(second.context, window: first.window, revision: 99)
    let restored = try await shelf.windows.load(window: first.window)
    #expect(restored?.focus == revised.ref)
    #expect(restored?.navigation == snapshot.navigation)
}

@Test func importFreezesFilesPairsSubtitlesAndMakesRetriesIdempotent() async throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let library = try Library(at: root.appendingPathComponent("Library.sqlite"))
    let audio = root.appendingPathComponent("Meeting.wav")
    let text = root.appendingPathComponent("Meeting.srt")
    let input = Data([0x01, 0x02, 0x03])
    try input.write(to: audio)
    try Data("1\n00:01:15,000 --> 00:01:20,000\n先试两周\n".utf8).write(to: text)
    let batch = try await ImportBatch.stage(urls: [audio, text], in: library, copy: nil)
    try Data([0x00]).write(to: audio)
    let ids = Set(batch.items.map(\.id))
    let records = try await batch.commit(selected: ids, space: .study, to: library)
    let duplicate = try await batch.commit(selected: ids, space: .study, to: library)
    #expect(records == duplicate)
    #expect(records.count == 2)
    #expect(records[0].content.fragments.first?.quote == "先试两周")
    #expect(try await library.original(records[0].ref) == input)
    let next = try await ImportBatch.stage(urls: [text], in: library, copy: nil)
    #expect(next.items.first?.duplicate == true)
    let shortcut = root.appendingPathComponent("shortcut.txt")
    try FileManager.default.createSymbolicLink(at: shortcut, withDestinationURL: audio)
    #expect(throws: WorkspaceError.invalidFile) { try FileAccess.read(shortcut) }
}

@Test func textRangesUseUTF16AndRejectAmbiguity() throws {
    let words = "⭐️👩🏽‍💻 原文 结束"
    let range = (words as NSString).range(of: "原文")
    let fragment = try TextAnchors.make(words, range: range)
    #expect(fragment.quote == "原文")
    let original = Content(title: "Text", text: words, fragments: [fragment])
    let unique = TextAnchors.revised(original, text: "开头 " + words)
    #expect(unique.fragments.first?.id == fragment.id)
    let ambiguous = TextAnchors.revised(original, text: words + words)
    #expect(ambiguous.fragments.isEmpty)
    #expect(ambiguous.fields["unresolvedAnchors"] == "1")
    #expect(throws: LibraryError.invalidAnchor) {
        try TextAnchors.make("😀", range: NSRange(location: 0, length: 1))
    }
}
