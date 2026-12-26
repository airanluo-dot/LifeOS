import Foundation
import Testing
@testable import LifeCore

@Suite("Boundary regressions")
struct BoundaryTests {
    @Test func scopedEdgeProjectionAndProvenance() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let records = try await f.db.commit([
            .create(kind: "note", content: Content(title: "Source", text: "Text")),
            .create(kind: "summary", content: Content(title: "Summary", text: "Derived copy"))
        ], reason: "seed")
        let note = records[0], summary = records[1]
        let relation = try await f.db.commit([.create(kind: "relation", content:
            Content(title: "hidden-title", edge: Edge(from: summary.ref, to: note.ref, kind: "derivedFrom"),
                    fields: ["private": "do-not-return"], payload: Data("unknown".utf8), validFromMS: 10))],
            reason: "derive")[0]
        let access = Access.selection([note.ref, summary.ref, relation.ref])
        let visible = try await f.db.neighbors(note.ref, as: access)
        #expect(visible.map(\.ref) == [relation.ref])
        let projection = String(decoding: try JSONEncoder().encode(visible), as: UTF8.self)
        for forbidden in ["hidden-title", "do-not-return", "author", "payload", "validFromMS"] {
            #expect(!projection.contains(forbidden))
        }
        await #expect(throws: LibraryError.unavailable) {
            try await f.db.explore(GraphQuery(start: note.ref, validAtMS: 9), as: access)
        }
        let subset = try await f.db.previewExport(objects: [summary.id])
        #expect(subset.missingDependencies == [note.id, relation.id])
        #expect(try await f.db.excerpt(summary.ref, as: access).text == "Derived copy")
        var quarantined = note.content
        quarantined.fields["memory"] = "quarantined"
        let revision = try await f.db.commit([.revise(base: note.ref, content: quarantined)], reason: "restrict")[0]
        #expect(await f.db.resolve(summary.ref, as: access) == .unavailable)
        let restored = try await f.db.restoreRevision(note.ref, replacing: revision.ref)
        #expect(restored.content.fields["memory"] == "quarantined")
        #expect(await f.db.resolve(summary.ref, as: access) == .unavailable)
        #expect(try await f.db.neighbors(summary.ref, as: .owner).count == 1)
    }


    @Test func excludedReferencesAreDependenciesNotAgentInputs() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let records = try await SampleLibrary.populate(f.db)
        let privateRef = records[3].ref, chosen = records[4].ref
        var state = CollectionState()
        state.add(privateRef)
        state.remove(privateRef)
        state.add(Reference(library: UUID(), object: UUID(), revision: UUID()))
        #expect(state.items.isEmpty)
        state.add(chosen)
        let item = try await f.db.commit([.create(kind: "selection", content: try state.frozen(title: "Saved"))],
                                         reason: "selection")[0]
        #expect(item.content.links == [chosen])
        #expect(try await f.db.previewExport(objects: [chosen.object, item.id]).missingDependencies == [privateRef.object])
        await #expect(throws: LibraryError.invalidLink) {
            try await f.db.export(to: f.dir.appendingPathComponent("blocked"), objects: [chosen.object, item.id])
        }
        #expect(try await f.db.check().issueCount == 0)
    }

    @Test func staleDerivedHeadCannotAuthorizeOldBaselineOrExposeQuarantinedContent() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let first = try await f.db.commit([.create(kind: "note", content: Content(title: "Note"))], reason: "seed")[0]
        var body = first.content
        body.fields["memory"] = "excluded"
        let next = try await f.db.commit([.revise(base: first.ref, content: body)], reason: "restrict")[0]
        let raw = try Database(url: f.file)
        try raw.run("UPDATE heads SET rev=? WHERE object=?", [.id(first.revision), .id(first.id)])
        #expect(try await f.db.latest(first.ref) == next)
        #expect(await f.db.resolve(first.ref, as: .selection([first.ref])) == .unavailable)
        await #expect(throws: LibraryError.conflict) {
            try await f.db.commit([.revise(base: first.ref, content: first.content)], reason: "stale")
        }
        #expect(try await f.db.history(first.ref).count == 2)
        try raw.run("INSERT INTO docs(object,body) VALUES('orphan','oops')")
        let report = try await f.db.check()
        #expect(report.issues.contains { $0.code == "index.orphan.docs" })
        #expect(report.nonIndexIssues == 0)
        let repaired = try await f.db.repairIndexes(recoveryPoint: f.dir.appendingPathComponent("before"))
        #expect(repaired.issueCount == 0)
    }

    @Test func futureKnowledgeDoesNotErasePriorHistory() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let old = try await f.db.commit([.create(kind: "decision", content: Content(title: "Before"))], reason: "seed")[0]
        let newer = try await f.db.commit([.revise(base: old.ref, content:
            Content(title: "Not yet known", knownMS: .max))], reason: "future")[0]
        let rows = try await f.db.timeSlice(TimeQuery(recordedThroughMS: newer.recordedMS))
        #expect(rows.map(\.ref) == [old.ref])
    }

    @Test func unknownCoreFieldsAndOmittedReceiptsAreRejected() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try await f.db.commit([.create(kind: "note", content: Content(title: "Preserve"))], reason: "seed")
        let dir = f.dir.appendingPathComponent("portable")
        try await f.db.export(to: dir)
        let manifest = dir.appendingPathComponent("manifest.json")
        let output = f.dir.appendingPathComponent("new")
        let original = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any])
        var changed = original
        changed["receipts"] = []
        try JSONSerialization.data(withJSONObject: changed).write(to: manifest)
        await #expect(throws: LibraryError.corrupt) { try await Library.restore(from: dir, to: output) }
        #expect(!FileManager.default.fileExists(atPath: output.path))
        changed = original
        let hashes = try #require(original["records"] as? [String])
        let line = try Data(contentsOf: dir.appendingPathComponent(hashes[0] + ".jsonl"))
        var record = try #require(try JSONSerialization.jsonObject(with: line) as? [String: Any])
        var content = try #require(record["content"] as? [String: Any])
        content["supplementalNote"] = "future field"
        record["content"] = content
        let changedLine = try JSONSerialization.data(withJSONObject: record) + Data([10])
        let hash = digest(changedLine)
        changed["records"] = [hash]
        try changedLine.write(to: dir.appendingPathComponent(hash + ".jsonl"))
        try JSONSerialization.data(withJSONObject: changed).write(to: manifest)
        await #expect(throws: LibraryError.unsupportedVersion) { try await Library.restore(from: dir, to: output) }
        #expect(!FileManager.default.fileExists(atPath: output.path))
    }
}
