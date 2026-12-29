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

@MainActor
@Test func composedCopiesApplyEveryKnownExclusionWithoutUnlockingOrPurgingOldEvidence() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let shelf = LibraryShelf(root: root)
    let source = try await shelf.create(name: "Original")
    let rows = try await source.store.commit([
        .create(kind: "note", content: Content(title: "Locked", text: "A", fields: ["locked": "true"])),
        .create(kind: "note", content: Content(title: "Later removed", text: "B")),
        .create(kind: "note", content: Content(title: "Visible", text: "C"))
    ], reason: "seed")
    let archive = root.appendingPathComponent("old")
    try await source.store.export(to: archive)
    let second = try await shelf.create(name: "Second copy", restoring: archive)
    let pristine = try await Library.compose(from: [archive, archive], to: root.appendingPathComponent("old-fork"))
    let nested = root.appendingPathComponent("old-fork-archive")
    try await pristine.export(to: nested)

    var privateData = rows[0].content
    privateData.fields["memory"] = "quarantined"
    let locked = try await source.store.commit([.revise(base: rows[0].ref, content: privateData)], reason: "policy")[0]
    try await second.store.setTrashed(rows[1].ref, true)
    let plan = try await second.store.previewEmptyTrash()
    try await second.store.emptyTrash(confirming: plan)
    let combined = try await shelf.create(name: "Fresh merge", composing: [archive, archive])
    // Opening the same shelf afresh forces inspection of closed managed copies.
    let reopened = LibraryShelf(root: root)
    let fork = try await reopened.create(name: "Nested", composing: [nested])
    let restored = try await reopened.create(name: "Restore old fork", restoring: nested)
    for target in [combined, fork, restored] {
        let db = target.store
        #expect(db.isRecovered)
        #expect(try await db.recoverySourceIDs().contains(source.store.id))
        for row in rows {
            let routes = try await db.migrationCandidates(for: row.ref)
            #expect(routes.count == 2)
            for pin in routes {
                #expect(try await db.read(pin).content == row.content)
                let current = try await db.latest(pin)
                if row.id == rows[2].id {
                    #expect(current.ref == pin)
                    #expect(try await db.excerpt(pin, as: .selection([pin])).text == "C")
                } else {
                    #expect(current.previous == pin.revision && current.content.fields["memory"] == "quarantined")
                    #expect(current.content.fields["locked"] == row.content.fields["locked"])
                    #expect(await db.resolve(pin, as: .selection([pin])) == .unavailable)
                }
            }
        }
        #expect(try await db.carryForwardFromSources([source.store.memoryRestrictions()]) == 0)
        #expect(try await db.check().issueCount == 0)
    }
    let unrelated = try await reopened.create(name: "Unrelated")
    let other = try await unrelated.store.memoryRestrictions()
    await #expect(throws: LibraryError.wrongLibrary) { try await fork.store.carryForwardFromSources([other]) }
    #expect(try await source.store.latest(rows[0].ref) == locked)
    #expect(await second.store.resolve(rows[1].ref) == .deleted)
    #expect(try await pristine.memoryRestrictions().objects.isEmpty)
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
