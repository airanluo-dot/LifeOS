import Foundation
import LifeCore
import LifeExtensions
import Testing

@Test func extensionToolsRespectExactGrantsAndLaterExclusions() async throws {
    let f = try ReadingFixture()
    defer { f.close() }
    try await f.install()
    let catalog = f.catalog, id = f.manifest.id, library = f.library
    let item = try await f.create()
    let denied = try await f.create(space: .restricted)
    let derived = try await f.create(links: [denied.ref])
    let first = item.ref(item.content.fragments[0].id)
    let second = item.ref(item.content.fragments[1].id)
    let projected = try await catalog.invoke(module: id, reference: second, approved: [second], in: library)
    #expect(projected.text == item.content.fragments[1].quote)
    let expected = try await library.excerpt(second, as: .selection([second]))
    #expect(projected == expected)
    for target in [first, item.ref, second.latest, denied.ref, derived.ref] {
        await #expect(throws: ModuleError.denied) {
            try await catalog.invoke(module: id, reference: target,
                                     approved: [second, denied.ref, derived.ref], in: library)
        }
    }
    var content = item.content
    content.fields["memory"] = "excluded"
    try await library.commit([.revise(base: item.ref, content: content)], reason: "owner revoked")
    await #expect(throws: ModuleError.denied) {
        try await catalog.invoke(module: id, reference: second, approved: [second], in: library)
    }
    let page = try await catalog.changes(module: id, approved: [second, denied.ref, derived.ref], in: library)
    #expect(page.events.isEmpty)
    let local = try String(contentsOf: f.folder.appendingPathComponent("catalog.json"), encoding: .utf8)
    #expect(!local.contains(item.content.fragments[1].quote))
    #expect(!local.contains(item.id.uuidString))
}

@Test func replayResumesFromAnOpaqueScopedCheckpoint() async throws {
    let f = try ReadingFixture()
    defer { f.close() }
    try await f.install()
    let id = f.manifest.id, library = f.library
    let first = try await f.create()
    let hidden = try await f.create(space: .restricted)
    let last = try await f.create()
    let a = first.ref(first.content.fragments[0].id)
    let b = last.ref(last.content.fragments[1].id)
    let grant = [b, a, a, hidden.ref]
    let firstPage = try await f.catalog.changes(module: id, approved: grant, in: library, limit: 2)
    #expect(firstPage.events.map(\.id) == [first.revision])
    #expect(firstPage.events.flatMap(\.excerpts).map(\.ref) == [a])
    #expect(!firstPage.caughtUp)
    let checkpoint = try JSONDecoder().decode(
        ModuleCheckpoint.self, from: JSONEncoder().encode(firstPage.checkpoint)
    )
    let reopened = try ExtensionCatalog(at: f.folder.appendingPathComponent("catalog.json"))
    let next = try await reopened.changes(module: id, approved: grant, in: library, after: checkpoint)
    #expect(next.caughtUp)
    #expect(next.events.flatMap(\.excerpts).map(\.ref) == [b])
    let replay = try await reopened.changes(module: id, approved: grant, in: library)
    #expect(replay.events == firstPage.events + next.events)
    let empty = try await reopened.changes(module: id, approved: grant, in: library, after: replay.checkpoint)
    #expect(empty.events.isEmpty)
    await #expect(throws: ModuleError.invalidCursor) {
        try await reopened.changes(module: id, approved: [a], in: library, after: checkpoint)
    }
    try await reopened.disable(id)
    try await reopened.enable(id, approving: f.manifest.capabilities)
    await #expect(throws: ModuleError.invalidCursor) {
        try await reopened.changes(module: id, approved: grant, in: library, after: checkpoint)
    }
}
