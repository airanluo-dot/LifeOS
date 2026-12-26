import Foundation
import Testing
@testable import LifeCore

@Suite("Folder identity and placement")
struct FolderTests {

    @Test func atlasStampsDetectWritersAndCannotBeReusedAcrossConnections() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let initial = try #require(try await f.db.atlasSnapshot(ifChangedSince: nil))
        #expect(initial.items.isEmpty)
        #expect(try await f.db.atlasSnapshot(ifChangedSince: initial.stamp) == nil)
        let entry = try await f.db.commit([.create(kind: "file", content: Content(title: "Document"))],
                                          reason: "Add file")[0]
        let revised = try #require(try await f.db.atlasSnapshot(ifChangedSince: initial.stamp))
        #expect(revised.items.map(\.ref) == [entry.ref])
        #expect(try await f.db.atlasSnapshot(ifChangedSince: revised.stamp) == nil)

        let second = try Library(at: f.file)
        let independent = try #require(try await second.atlasSnapshot(ifChangedSince: revised.stamp))
        #expect(independent.stamp != revised.stamp)
        #expect(independent.items == revised.items)
        let before = try await f.db.atlasSnapshot(ifChangedSince: revised.stamp)?.stamp ?? revised.stamp
        let folder = try await second.createFolder(title: "Shared", children: [entry.ref])
        let moved = try #require(try await f.db.atlasSnapshot(ifChangedSince: before))
        #expect(moved.items.map(\.ref) == [folder.ref, entry.ref])
        #expect(moved.items.last?.parent == folder.id)
        #expect(try await f.db.atlasSnapshot(ifChangedSince: moved.stamp) == nil)

        try await f.db.rebuild()
        let rebuilt = try #require(try await f.db.atlasSnapshot(ifChangedSince: moved.stamp))
        #expect(rebuilt.items == moved.items)
    }

    @Test func hierarchyIsUnpagedAndPointsToCurrentChildrenWithoutRewritingPins() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let rows = try await f.db.commit((0..<95).map { n in
            .create(kind: "note", content: Content(title: "同名", text: "Entry \(n)", occurredMS: Int64(n)))
        }, reason: "Synthetic library")
        let empty = try await f.db.createFolder(title: "Empty")
        let child = try await f.db.createFolder(title: "同名", children: [rows[1].ref, rows[0].ref])
        let parent = try await f.db.createFolder(title: "Root", children: [empty.ref, child.ref])
        let newer = try await f.db.commit([.revise(base: rows[1].ref, content: Content(title: "Revised", text: "Changed"))],
                                          reason: "Correction")[0]
        let items = try await f.db.atlasItems()
        #expect(items.count == 98)
        #expect(items.suffix(5).map(\.ref) == [parent.ref, empty.ref, child.ref, newer.ref, rows[0].ref])
        #expect(items.suffix(5).map(\.parent) == [nil, parent.id, parent.id, child.id, child.id])
        #expect(items.last?.occurredMS == 0)
        #expect(items.last?.recordedMS == rows[0].recordedMS)
        #expect(try await f.db.read(child.ref).content.links == [rows[1].ref, rows[0].ref])
        #expect(try await f.db.latest(child.ref).ref == child.ref)
        #expect(try await f.db.impacted(by: rows[1].ref).isEmpty)
        try await f.db.rebuild()
        #expect(try await f.db.atlasItems() == items)
        #expect(try await f.db.check().issueCount == 0)
    }

    @Test func movingAnItemMaintainsOneParentAndSingleTransaction() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let item = try await f.db.commit([.create(kind: "note", content: Content(title: "a"))], reason: "note")[0]
        let source = try await f.db.createFolder(title: "Folder", children: [item.ref], expecting: [])
        let target = try await f.db.createFolder(title: "Folder")
        try await f.db.moveItems([item.ref], to: target.ref, expecting: [source.ref])
        let revisedSource = try await f.db.latest(source.ref)
        let revisedTarget = try await f.db.latest(target.ref)
        #expect(revisedSource.content.links.isEmpty)
        #expect(revisedTarget.content.links == [item.ref])
        #expect(try await f.db.read(source.ref).content.links == [item.ref])
        #expect(try await f.db.history(item.ref).count == 1)
        await #expect(throws: LibraryError.conflict) {
            try await f.db.moveItems([item.ref], to: nil, expecting: [source.ref])
        }
        await #expect(throws: LibraryError.conflict) {
            try await f.db.moveItems([item.ref], to: source.ref, expecting: [revisedTarget.ref])
        }
        let renamed = try await f.db.renameFolder(revisedTarget.ref, to: "  New title  ")
        #expect(renamed.id == target.id)
        #expect(renamed.content.title == "New title")
        await #expect(throws: LibraryError.conflict) {
            try await f.db.renameFolder(revisedTarget.ref, to: "stale")
        }
        let grouped = try await f.db.createFolder(title: "Nested", under: renamed.ref, children: [item.ref],
                                                 expecting: [renamed.ref])
        let root = try await f.db.latest(renamed.ref)
        #expect(root.content.links == [grouped.ref])
        try await f.db.moveItems([item.ref], to: nil, expecting: [grouped.ref])
        #expect(try await f.db.atlasItems().first { $0.id == item.id }?.parent == nil)
        let history = try await f.db.history(grouped.ref)
        #expect(history.count == 2)
        try await f.db.moveItems([item.ref], to: nil, expecting: [])
        #expect(try await f.db.history(grouped.ref) == history)
    }

    @Test func concurrentPlacementUsesSourceAndDestinationBaselines() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let peer = try Library(at: f.file)
        let leaf = try await f.db.commit([.create(kind: "event", content: Content(title: "Exam"))], reason: "seed")[0]
        let left = try await f.db.createFolder(title: "Left")
        let right = try await f.db.createFolder(title: "Right")
        let successes = await withTaskGroup(of: Bool.self) { group in
            for (database, folder) in [(f.db, left), (peer, right)] {
                group.addTask { (try? await database.moveItems([leaf.ref], to: folder.ref, expecting: [])) != nil }
            }
            var count = 0
            for await success in group where success { count += 1 }
            return count
        }
        #expect(successes == 1)
        #expect(try await peer.atlasItems().filter { $0.parent != nil }.map(\.ref) == [leaf.ref])
        #expect(try await f.db.check().issueCount == 0)
    }

    @Test func cyclesDuplicateParentsAndStaleOrForeignReferencesRollback() async throws {
        let f = try Fixture(), other = try Fixture()
        defer { f.cleanup(); other.cleanup() }
        let file = try await f.db.commit([.create(kind: "note", content: Content(title: "Example"))], reason: "seed")[0]
        let child = try await f.db.createFolder(title: "Child", children: [file.ref])
        let root = try await f.db.createFolder(title: "Root", children: [child.ref])
        let foreign = try await other.db.createFolder(title: "Foreign")
        let initial = try await f.db.atlasItems()
        await #expect(throws: LibraryError.invalidLink) {
            try await f.db.moveItems([root.ref], to: child.ref)
        }
        await #expect(throws: LibraryError.invalidLink) {
            try await f.db.moveItems([child.ref], to: child.ref)
        }
        await #expect(throws: LibraryError.invalidCommand) {
            try await f.db.moveItems([child.ref, file.ref], to: nil)
        }
        await #expect(throws: LibraryError.wrongLibrary) {
            try await f.db.moveItems([file.ref], to: foreign.ref)
        }
        await #expect(throws: LibraryError.invalidReference) {
            try await f.db.moveItems([file.ref(UUID())], to: nil)
        }
        await #expect(throws: LibraryError.invalidReference) {
            try await f.db.moveItems([file.ref.latest], to: nil)
        }
        await #expect(throws: LibraryError.invalidLink) {
            try await f.db.commit([.revise(base: child.ref, content: Content(title: "Child", links: [root.ref]))],
                                  reason: "Bypass attempt")
        }
        await #expect(throws: LibraryError.conflict) {
            try await f.db.commit([
                .create(kind: "note", content: Content(title: "Must roll back")),
                .create(kind: "folder", content: Content(title: "Duplicated parent", links: [file.ref]))
            ], reason: "Duplicate placement")
        }
        await #expect(throws: LibraryError.unavailable) {
            try await f.db.commit([.create(kind: "folder", content: Content(title: "No"))],
                                  author: "extension:untrusted", reason: "No implicit tool")
        }
        #expect(try await f.db.atlasItems() == initial)
        #expect(try await f.db.history(child.ref).count == 1)
        let renamed = try await f.db.commit([.revise(base: file.ref, content: Content(title: "New"))], reason: "Edit")[0]
        await #expect(throws: LibraryError.conflict) {
            try await f.db.moveItems([file.ref], to: nil)
        }
        #expect(try await f.db.latest(file.ref) == renamed)
    }

    @Test func permissionsTrashExportAndComposedCopiesStayIndependent() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let items = try await SampleLibrary.populate(f.db)
        let secret = try #require(items.first { $0.space == .restricted })
        let audio = try #require(items.first { $0.kind == "audio" })
        let other = try #require(items.first { $0.kind == "relation" })
        let folder = try await f.db.createFolder(title: "Class", children: [secret.ref, audio.ref])
        let visible = try await f.db.atlasItems()
        #expect(!visible.contains { $0.kind == "relation" })
        await #expect(throws: LibraryError.invalidCommand) {
            try await f.db.createFolder(title: "Wrong", children: [other.ref])
        }
        #expect(try await f.db.search("Class", as: .selection([folder.ref])).isEmpty)
        #expect(await f.db.resolve(secret.ref, as: .selection([folder.ref, secret.ref])) == .unavailable)
        let clip = audio.ref(audio.content.fragments[1].id)
        #expect(try await f.db.excerpt(clip, as: .selection([clip])).text == "先试两周")
        #expect(try await f.db.previewExport(objects: [folder.id]).missingDependencies == [secret.id, audio.id])
        await #expect(throws: LibraryError.invalidCommand) {
            try await f.db.setTrashed(folder.ref, true)
        }
        let deleted = try await f.db.setTrashed(secret.ref, true)
        #expect(try await f.db.atlasItems().contains { $0.id == secret.id } == false)
        let restored = try await f.db.setTrashed(deleted.ref, false)
        #expect(try await f.db.atlasItems().first { $0.ref == restored.ref }?.parent == folder.id)
        let export = f.dir.appendingPathComponent("Archive")
        try await f.db.export(to: export)
        let copy = try await Library.restore(from: export, to: f.dir.appendingPathComponent("Copy"))
        try await copy.rebuild()
        let snapshot = try await f.db.atlasItems()
        #expect(try await copy.atlasItems() == snapshot)
        let combined = try await Library.compose(from: [export, export], to: f.dir.appendingPathComponent("Merge"))
        let merged = try await combined.atlasItems()
        #expect(merged.count == snapshot.count * 2)
        let parents = Set(merged.filter { $0.kind == "folder" }.map(\.id))
        #expect(parents.count == 2)
        #expect(Set(merged.filter { $0.kind == "audio" }.compactMap(\.parent)) == parents)
        #expect(try await combined.check().issueCount == 0)
    }

    @Test func lockedFoldersRejectMemberChangesAndUntitledBranchesAreInvalid() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let record = try await f.db.commit([.create(kind: "note", content: Content(title: "A"))], reason: "seed")[0]
        let folder = try await f.db.createFolder(title: "F", children: [record.ref])
        var body = folder.content
        body.fields["locked"] = "true"
        let locked = try await f.db.commit([.revise(base: folder.ref, content: body)], reason: "lock")[0]
        await #expect(throws: LibraryError.locked) { try await f.db.moveItems([record.ref], to: nil) }
        await #expect(throws: LibraryError.locked) { try await f.db.renameFolder(locked.ref, to: "renamed") }
        await #expect(throws: LibraryError.locked) { try await f.db.createFolder(title: "child", under: locked.ref) }
        for invalid in ["  ", "../No", ".", "..", "a\\b"] {
            await #expect(throws: LibraryError.self) { try await f.db.createFolder(title: invalid) }
        }
        #expect(try await f.db.atlasItems().map(\.ref) == [locked.ref, record.ref])
        #expect(try await f.db.check().issueCount == 0)
    }

    @Test func deepHierarchyIsIterative() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        var changes = [Change]()
        var children = [Reference]()
        for n in 0..<1050 {
            let object = UUID(), revision = UUID()
            changes.append(.insert(id: object, revision: revision, kind: "folder",
                                   content: Content(title: "Folder \(n)", links: children)))
            children = [Reference(library: f.db.id, object: object, revision: revision)]
        }
        try await f.db.commit(changes, reason: "Deep fixture")
        let rows = try await f.db.atlasItems()
        #expect(rows.count == 1050)
        #expect(rows.first?.ref == children.first)
        #expect(rows.last?.title == "Folder 0")
    }
}

@Test func inaccessibleFolderCannotLeakAsARelationEndpointOrEvidenceRoot() async throws {
    let f = try Fixture()
    defer { f.cleanup() }
    let note = try await f.db.commit([.create(kind: "note", content: Content(title: "E", text: "event"))],
                                     reason: "seed")[0]
    let folder = try await f.db.createFolder(title: "F")
    let edge = try await f.db.commit([.create(kind: "relation", content:
        Content(title: "R", edge: Edge(from: note.ref, to: folder.ref, kind: "cites")))], reason: "link")[0]
    let scope = Access.selection([note.ref, folder.ref, edge.ref])
    #expect(await f.db.resolve(folder.ref, as: scope) == .unavailable)
    #expect(try await f.db.neighbors(note.ref, as: scope).isEmpty)
    #expect(try await f.db.explore(GraphQuery(start: note.ref), as: scope).hops.isEmpty)
    #expect(try await !f.db.evidence(for: note.ref, as: scope).roots.contains(folder.ref))
    #expect(try await f.db.neighbors(note.ref).map(\.ref) == [edge.ref])
}
