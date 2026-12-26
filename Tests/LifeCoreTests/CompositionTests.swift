import Foundation
import Testing
import LifeCore

@Suite("Library identity and routing")
struct CompositionTests {
    @Test func mergePreservesBothHistoriesAndRoutesThroughAnotherFork() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let sample = try await SampleLibrary.populate(f.db)
        let audio = sample[0], claim = sample[4]
        let old = audio.ref(audio.content.fragments[1].id)
        var selection = CollectionState()
        selection.add(old)
        selection.add(claim.ref)
        selection.add(sample[3].ref)
        selection.remove(sample[3].ref)
        let saved = try await f.db.commit([
            .create(kind: "selection", content: try selection.frozen(title: "Pinned")),
            .create(kind: "bookmark", content: Content(title: "Clip", text: old.url.absoluteString, links: [old])),
            .create(kind: "org.example.custom", content: Content(title: "Binary", payload: Data([0, 42, 255])))
        ], reason: "Save")
        let original = f.dir.appendingPathComponent("archive-a")
        try await f.db.export(to: original)
        var changes = audio.content
        changes.title = "A different history"
        let edit = try await f.db.commit([.revise(base: audio.ref, content: changes)], reason: "Fork")[0]
        let later = f.dir.appendingPathComponent("archive-b")
        try await f.db.export(to: later)
        let destination = f.dir.appendingPathComponent("composed.sqlite")
        let merged = try await Library.compose(from: [original, later], to: destination)
        #expect(merged.id != f.db.id)
        let candidates = try await merged.migrationCandidates(for: old)
        #expect(candidates.count == 2)
        #expect(Set(candidates.map(\.object)).count == 2)
        #expect(Set(candidates.compactMap(\.revision)).count == 2)
        #expect(candidates.allSatisfy { $0.fragment == old.fragment && $0.library == merged.id })
        #expect(try await merged.migrationCandidates(for: edit.ref).count == 1)
        #expect(await merged.resolve(old) == .wrongLibrary)
        for choice in candidates {
            let object = try await merged.read(choice)
            #expect(object.content.title == audio.content.title)
            #expect(try await merged.neighbors(choice).count == 1)
            #expect(try await merged.excerpt(choice, as: .selection([choice])).text == "先试两周")
        }
        let snapshots = try await merged.migrationCandidates(for: saved[0].ref)
        for link in snapshots {
            let snapshot = try await merged.read(link)
            let restored = try CollectionState(restoring: snapshot.content)
            #expect(restored.items.count == 2)
            #expect(candidates.contains(restored.items[0]))
            #expect(restored.excluded.first?.library == merged.id)
            let excluded = try #require(restored.excluded.first)
            #expect(await merged.resolve(excluded, as: .selection([excluded])) == .unavailable)
        }
        let opaque = try await merged.migrationCandidates(for: saved[2].ref)
        #expect(try await merged.read(opaque[1]).content.payload == Data([0, 42, 255]))
        let bookmarks = try await merged.migrationCandidates(for: saved[1].ref)
        #expect(try await merged.read(bookmarks[1]).content.text == old.url.absoluteString)
        #expect(try await merged.read(bookmarks[1]).content.links == [candidates[1]])
        let archive = f.dir.appendingPathComponent("composed")
        try await merged.export(to: archive)
        let fork = try await Library.compose(from: [archive], to: f.dir.appendingPathComponent("fork"))
        #expect(try await fork.migrationCandidates(for: old).count == 2)
        #expect(try await fork.migrationCandidates(for: candidates[1]).count == 1)
        #expect(try await fork.check().issueCount == 0)
        await #expect(throws: LibraryError.destinationExists) {
            try await Library.compose(from: [original], to: destination)
        }
        #expect(try await f.db.read(edit.ref) == edit)
    }

    @Test func incompleteCompositionNeverPublishesOutput() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let records = try await SampleLibrary.populate(f.db)
        let partial = f.dir.appendingPathComponent("partial")
        try await f.db.export(to: partial, objects: [records[0].id])
        let destination = f.dir.appendingPathComponent("merged.sqlite")
        await #expect(throws: LibraryError.invalidCommand) {
            try await Library.compose(from: [partial], to: destination)
        }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }
}
