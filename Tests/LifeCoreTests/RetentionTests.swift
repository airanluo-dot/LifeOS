import Foundation
import Testing
@testable import LifeCore

@Suite("Reversible removal and confirmed erasure")
struct RetentionTests {
    @Test func purgeRequiresSeparateRemovalOfReferencesAndRejectsStaleApprovals() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let file = try ImportItem(name: "evidence.md", data: Data("synthetic-erasure-needle".utf8))
        let request = UUID()
        let source = try await f.db.commit([file.change], originals: [file.data], reason: "import", request: request)[0]
        let claim = try await f.db.commit([.create(kind: "claim",
            content: Content(title: "Remove me", text: "Private inference", links: [source.ref]))], reason: "claim")[0]
        let removed = try await f.db.setTrashed(source.ref, true)
        #expect(try await f.db.search("synthetic-erasure-needle").isEmpty)
        #expect(try await f.db.trash().map(\.ref) == [removed.ref])
        #expect(await f.db.resolve(source.ref, as: .selection([source.ref])) == .unavailable)
        #expect(await f.db.resolve(claim.ref, as: .selection([claim.ref])) == .unavailable)
        let blocked = try await f.db.previewEmptyTrash()
        #expect(blocked.blockers == [claim.ref])
        await #expect(throws: LibraryError.invalidCommand) { try await f.db.emptyTrash(confirming: blocked) }
        let restored = try await f.db.setTrashed(removed.ref, false)
        #expect(try await f.db.original(restored.ref) == file.data)
        #expect(try await f.db.trash().isEmpty)
        let before = f.dir.appendingPathComponent("before")
        try await f.db.export(to: before)
        try await f.db.setTrashed(restored.ref, true)
        try await f.db.setTrashed(claim.ref, true)
        let preview = try await f.db.previewEmptyTrash()
        #expect(preview.items.count == 2)
        #expect(preview.removableOriginals == 1)
        #expect(preview.revisions == 6)
        let other = try Library(at: f.file)
        await #expect(throws: LibraryError.invalidCommand) { try await other.emptyTrash(confirming: preview) }
        let keep = try await other.commit([.create(kind: "note", content: Content(title: "Unrelated"))], reason: "new")[0]
        await #expect(throws: LibraryError.conflict) { try await f.db.emptyTrash(confirming: preview) }
        let plan = try await f.db.previewEmptyTrash()
        try await f.db.emptyTrash(confirming: plan)
        try await f.db.emptyTrash(confirming: plan)
        #expect(try await f.db.trash().isEmpty)
        #expect(try await f.db.list() == [keep])
        #expect(await other.resolve(source.ref) == .deleted)
        #expect(await other.resolve(source.ref, as: .selection([source.ref])) == .unavailable)
        #expect(try await other.duplicates(of: digest(file.data)).isEmpty)
        await #expect(throws: LibraryError.repeatedRequest) {
            try await f.db.commit([file.change], originals: [file.data], reason: "import", request: request)
        }
        await #expect(throws: LibraryError.deleted) {
            try await f.db.commit([file.change], originals: [file.data], reason: "again")
        }
        let folder = f.dir.appendingPathComponent("sanitized")
        try await f.db.export(to: folder)
        for entry in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            let data = try Data(contentsOf: entry)
            #expect(data.range(of: file.data) == nil)
            #expect(data.range(of: Data("Private inference".utf8)) == nil)
        }
        let portable = try await Library.restore(from: folder, to: f.dir.appendingPathComponent("fresh"))
        #expect(try await portable.check().issueCount == 0)
        let old = try await Library.restore(from: before, to: f.dir.appendingPathComponent("old"))
        let carried = try await old.carryForward([portable.memoryRestrictions()])
        #expect(carried == 2)
        #expect(await old.resolve(source.ref, as: .selection([source.ref])) == .unavailable)
    }

    @Test func bytesSharedByIndependentObjectsStayAvailable() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let data = Data([0, 1, 255])
        let left = try ImportItem(name: "a.dat", data: data)
        let right = try ImportItem(name: "b.dat", data: data)
        let records = try await f.db.commit([left.change, right.change], originals: [data], reason: "two origins")
        try await f.db.setTrashed(records[0].ref, true)
        let plan = try await f.db.previewEmptyTrash()
        #expect(plan.sharedOriginals == 1)
        #expect(plan.removableOriginals == 0)
        try await f.db.emptyTrash(confirming: plan)
        #expect(try await f.db.original(records[1].ref) == data)
        #expect(try await f.db.check().issueCount == 0)
    }
}
