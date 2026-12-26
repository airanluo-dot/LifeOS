import LifeCore
import LifeAgent
import Foundation
import Testing
@testable import LifeWorkspace

@MainActor
@Test func restorationCarriesKnownExclusionsWithoutRewritingTheSource() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let shelf = LibraryShelf(root: root)
    let original = try await shelf.create(name: "Synthetic")
    let store = original.store
    let record = try await store.commit([.create(kind: "note", content:
        Content(title: "Evidence", text: "Originally visible"))], reason: "import")[0]
    let archive = root.appendingPathComponent("old")
    try await store.export(to: archive)
    let excluded = try await store.commit([MemoryAction.exclude.apply(to: record)], reason: "exclude")[0]
    let copy = try await shelf.create(name: "Recovered", restoring: archive)
    #expect(copy.store.isRecovered)
    #expect(!store.isRecovered)
    #expect(try await copy.store.latest(record.ref).content.fields["memory"] == "quarantined")
    #expect(await copy.store.resolve(record.ref, as: .selection([record.ref])) == .unavailable)
    #expect(try await copy.store.read(record.ref) == record)
    #expect(try await store.latest(record.ref) == excluded)
    #expect(try await copy.store.check().issueCount == 0)
    let restored = try await shelf.reopen(copy.location.id)
    #expect(restored.store.isRecovered)
    let another = try await shelf.create(name: "Different")
    await #expect(throws: LibraryError.wrongLibrary) {
        try await copy.store.carryForward([another.store.memoryRestrictions()])
    }
}

@Test func keyedCSVReorderPreservesReferencesAndAvoidsFalseImpact() async throws {
    let initial = "id,notes\n1,先试两周\n2,周三晚复习"
    let changed = "id,notes\n2,周三晚复习\n1,先试两周"
    let material = try ImportItem(name: "notes.csv", data: Data(initial.utf8))
    let moved = TextAnchors.revised(material.content, text: changed)
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: file) }
    let store = try Library(at: file.appendingPathComponent("library.sqlite"))
    let record = try await store.commit([material.change], originals: [material.data], reason: "import")[0]
    let ref = record.ref(try #require(record.content.fragments.first(where: { $0.quote == "先试两周" })).id)
    try await store.commit([.create(kind: "claim", content: Content(title: "Test", links: [ref]))], reason: "claim")
    let new = try await store.commit([.revise(base: record.ref, content: moved)], reason: "reorder")[0]
    #expect(try await store.compare(record.ref, new.ref).reordered)
    #expect(try await store.affectedByRevision(new.ref).isEmpty)
    #expect(try await store.relocate(ref).status == .reliable)
    #expect(try OpenFormats.locations(in: new.content).count == 4)
}
