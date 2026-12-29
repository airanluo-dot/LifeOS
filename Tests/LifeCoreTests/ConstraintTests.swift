import Foundation
import Testing
@testable import LifeCore

@Suite("0.3 shared selection guards")
struct ConstraintTests {
    @Test func checksAllOriginsAndRollsBackAConflictingMutation() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let pin = try await f.db.commit([
            .create(kind: "note", space: .work, content: Content(title: "Restricted to work", text: "Example"))
        ], reason: "synthetic")[0].ref
        let derived = try await f.db.commit([
            .create(kind: "artifact", space: .study, content: Content(title: "Mixed", text: "Excerpt", links: [pin]))
        ], reason: "synthetic")[0]
        let study = ScopedSelection([derived.ref], spaces: [.study])
        let both = ScopedSelection([derived.ref], spaces: [.study, .work])
        await #expect(throws: LibraryError.unavailable) { try await f.db.projected(study) }
        #expect(try await f.db.projected(both).map(\.text) == ["Excerpt"])
        let constraints = CommitConstraints(current: [derived.ref], selections: [both])
        let request = UUID()
        let change = Change.revise(base: derived.ref, content: Content(title: "Edit"))
        await #expect(throws: LibraryError.conflict) {
            try await f.db.commit([change], reason: "edit", request: request, constraints: constraints)
        }
        #expect(try await f.db.latest(derived.ref) == derived)
        _ = try await f.db.commit([change], reason: "edit", request: request)
        await #expect(throws: LibraryError.conflict) { try await f.db.checkConstraints(constraints) }
        let blocker = Change.revise(base: pin, content: Content(title: "Work", fields: ["memory": "excluded"]))
        _ = try await f.db.commit([blocker], reason: "exclude")
        await #expect(throws: LibraryError.unavailable) { try await f.db.projected(both) }
    }

    @Test func originalRequestFingerprintRemainsReplayableAfterReopening() async throws {
        struct Old: Encodable {
            let changes: [Change]
            let files: [String]
            let author: String
            let reason: String
            let validating: [Reference]
        }
        let f = try Fixture()
        defer { f.cleanup() }
        let request = UUID()
        let body = Old(changes: [.create(kind: "note", content: Content(title: "Example"))], files: [],
                       author: "user", reason: "original", validating: [])
        let created = try await f.db.commit(body.changes, reason: body.reason, request: request)
        let original = try digest(encode(body))
        let db = try Database(url: f.file, readOnly: true)
        #expect(try db.scalar("SELECT fingerprint FROM receipts WHERE id=?", [.id(request)])?.text == original)
        let other = try Library(at: f.file)
        let replay = try await other.commit(body.changes, reason: body.reason, request: request)
        #expect(created == replay)
        await #expect(throws: LibraryError.repeatedRequest) {
            try await other.commit(body.changes, reason: body.reason, request: request,
                                   constraints: CommitConstraints(current: [created[0].ref]))
        }
    }

    @Test func absentDependencyMustNotBeInstalledByAConcurrentWriter() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let id = UUID()
        let guardSet = CommitConstraints(absent: [id])
        try await f.db.checkConstraints(guardSet)
        let other = try Library(at: f.file)
        _ = try await other.commit([.create(id: id, kind: "note", content: Content(title: "Catalog"))], reason: "test")
        await #expect(throws: LibraryError.conflict) {
            try await f.db.commit([.create(kind: "note", content: Content(title: "Rejected"))],
                                  reason: "raced", constraints: guardSet)
        }
        #expect(try await f.db.list().count == 1)
    }
}
