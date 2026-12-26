import Foundation
import LifeAgent
import LifeCore
import LifeExtensions
import Testing

/// External fixtures need only manifest.json and article.json. No registration
/// in LifeCore or recompilation of a per-type adapter. Only synthetic data!
@Test func extensionHandoff() async throws {
    let source = ProcessInfo.processInfo.environment["LIFEOS_EXTENSION_SAMPLE"]
        .map { URL(fileURLWithPath: $0, isDirectory: true) } ?? ReadingFixture.sample
    let f = try ReadingFixture(source: source)
    defer { f.close() }
    let id = f.manifest.id
    try await f.install()
    let notes = try await f.library.commit([
        .create(kind: "note", content: Content(title: "Context", text: "Synthetic context"))
    ], reason: "handoff.context")
    let note = try #require(notes.first)
    let original = try await f.create(links: [note.ref])
    let card = await f.catalog.render(original)
    try #require(!card.isFallback && card.rows.count >= 2)
    #expect(card.title == original.content.title)
    #expect(card.links == [note.ref])
    let first = card.rows[0].ref, second = card.rows[1].ref
    #expect(first.revision == original.revision)
    #expect(first != second)
    let jump = try Reference(url: second.url)
    let matches = try await f.library.search(String(card.rows[1].value.prefix(16)), kind: f.manifest.kind)
    #expect(matches.contains { $0.ref == jump && $0.text == card.rows[1].value })

    var collection = CollectionState()
    collection.add(jump)
    collection.add(note.ref)
    collection.add(first)
    collection.remove(note.ref)
    #expect(collection.items == [second, first])
    let saved = try await f.library.commit([
        .create(kind: "selection", content: try collection.frozen(title: "Handoff"))
    ], reason: "handoff.selection")
    let selection = try #require(saved.first)

    let excerpt = try await f.catalog.invoke(module: id, reference: jump, approved: [second], in: f.library)
    #expect(excerpt.text == card.rows[1].value)
    await #expect(throws: ModuleError.denied) {
        try await f.catalog.invoke(module: id, reference: first, approved: [second], in: f.library)
    }
    let review = ReviewEngine(library: f.library)
    let ticket = try await review.prepare(inputs: collection.items)
    let result = try await review.approve(ticket, read: true, draft: true, send: false)
    #expect(result.artifact.content.links == collection.items)
    #expect(result.review.content.links == collection.items)
    #expect(result.run.content.fields["externalCalls"] == "0")
    let bytes = try await f.catalog.exportOriginal(original, from: f.library)
    #expect(bytes == f.document)

    let package = f.folder.appendingPathComponent("export")
    try await f.library.export(to: package)
    try await f.catalog.uninstall(id)
    let restored = try await Library.restore(from: package, to: f.folder.appendingPathComponent("clean.sqlite"))
    try await restored.rebuild()
    let retrieved = try await restored.read(jump)
    let fallback = await f.catalog.render(retrieved)
    #expect(fallback.isFallback)
    #expect(fallback.rows.map(\.ref) == card.rows.map(\.ref))
    #expect(fallback.links == card.links)
    let sourceBytes = try await restored.original(jump)
    #expect(sourceBytes == f.document)
    for record in [note, original, selection, result.review, result.artifact, result.run] {
        let recovered = try await restored.read(record.ref)
        #expect(recovered == record)
    }
    let restoredSelection = try await restored.read(selection.ref)
    let recovered = try CollectionState(restoring: restoredSelection.content)
    #expect(recovered.items == collection.items)
    #expect(recovered.excluded == collection.excluded)
    let evidence = try await restored.excerpt(jump, as: .selection([jump]))
    #expect(evidence == excerpt)
    try await f.install()
    let reactivated = await f.catalog.render(retrieved)
    #expect(reactivated == card)
}
