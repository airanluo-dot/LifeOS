import Foundation
import Testing
@testable import LifeCore

@Suite("Merged archives · owner recovery and one-way restrictions")
struct CompositionRecoveryTests {
    @Test(arguments: [false, true])
    func retiredIdentitiesCannotMaskLiveCopiesOrReactivateRequests(reversed: Bool) async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let erased = UUID(), kept = UUID(), request = UUID(), trashRequest = UUID()
        let changes: [Change] = [
            .create(id: erased, kind: "note", content: Content(title: "Erase", text: "Original evidence")),
            .create(id: kept, kind: "note", content: Content(title: "Keep", text: "Independent evidence"))
        ]
        let rows = try await f.db.commit(changes, reason: "pair", request: request)
        let before = f.dir.appendingPathComponent("before"), after = f.dir.appendingPathComponent("after")
        try await f.db.export(to: before)
        try await f.db.setTrashed(rows[0].ref, true, request: trashRequest)
        let plan = try await f.db.previewEmptyTrash()
        try await f.db.emptyTrash(confirming: plan)
        try await f.db.export(to: after)

        // The same object UUID in a different logical library is independent.
        let peer = try Library(at: f.dir.appendingPathComponent("peer.sqlite"))
        let peerRecord = try await peer.commit([
            .create(id: erased, kind: "note", content: Content(title: "Other", text: "Separate library"))
        ], reason: "other", request: request)[0]
        let peerArchive = f.dir.appendingPathComponent("peer")
        try await peer.export(to: peerArchive)

        let inputs = reversed ? [after, peerArchive, before] : [before, peerArchive, after]
        let merged = try await Library.compose(from: inputs, to: f.dir.appendingPathComponent("merged"))
        let found = try await merged.migrationCandidates(for: rows[0].ref)
        let old = try #require(found.first)
        #expect(found.count == 1 && old.object != erased)
        #expect(try await merged.read(old).content == rows[0].content)
        #expect(try await merged.latest(old).content.fields["memory"] == "quarantined")
        #expect(await merged.resolve(old, as: .selection([old])) == .unavailable)
        let peerRoutes = try await merged.migrationCandidates(for: peerRecord.ref)
        let separate = try #require(peerRoutes.first)
        #expect(separate.object != erased && separate.object != old.object)
        #expect(try await merged.excerpt(separate, as: .selection([separate])).text == "Separate library")
        let survivors = try await merged.migrationCandidates(for: rows[1].ref)
        #expect(survivors.count == 2)
        for survivor in survivors {
            #expect(try await merged.excerpt(survivor, as: .selection([survivor])).text == "Independent evidence")
        }

        let archive = f.dir.appendingPathComponent("roundtrip")
        try await merged.export(to: archive)
        let copy = try await Library.restore(from: archive, to: f.dir.appendingPathComponent("restored"))
        for library in [merged, copy] {
            let markers = try await library.erasureMarkers()
            let marker = try #require(markers.first)
            #expect(marker.objects == [erased] && marker.requests.contains(request))
            #expect(marker.requests.subtracting([request, trashRequest]).count == 1)
            for key in marker.requests {
                await #expect(throws: LibraryError.repeatedRequest) {
                    try await library.commit(changes, reason: "pair", request: key)
                }
            }
            await #expect(throws: LibraryError.deleted) {
                try await library.commit([changes[0]], reason: "reuse erased identity")
            }
            #expect(try await library.check().issueCount == 0)
        }
        #expect(await f.db.resolve(rows[0].ref) == .deleted)
        #expect(try await f.db.read(rows[1].ref) == rows[1])
        #expect(try await peer.read(peerRecord.ref) == peerRecord)
    }

    @Test func failedLastBatchRollsBackTheEntirePolicyUpdate() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let archive = f.dir.appendingPathComponent("snapshot")
        let rows = try await f.db.commit((0...256).map {
            .create(kind: "note", content: Content(title: "Synthetic \($0)"))
        }, reason: "seed")
        try await f.db.export(to: archive)
        try await f.db.commit(rows.map { item in
            var value = item.content
            value.fields["memory"] = "excluded"
            return .revise(base: item.ref, content: value)
        }, reason: "exclude")
        let policy = try await f.db.memoryRestrictions()
        let copy = try await Library.restore(from: archive, to: f.dir.appendingPathComponent("restored"))
        let start = try await copy.changeSequence()
        let last = try #require(rows.map(\.id).max { $0.uuidString < $1.uuidString })
        try await copy.abortRecoveryWrite(for: last)
        await #expect(throws: StoreFailure.self) { try await copy.carryForward([policy]) }
        #expect(try await copy.changeSequence() == start)
        #expect(try await copy.memoryRestrictions().objects.isEmpty)
        try await copy.removeRecoveryFault()
        #expect(try await copy.carryForward([policy]) == rows.count)
        #expect(try await copy.carryForward([policy]) == 0)
        #expect(try await copy.memoryRestrictions().objects == policy.objects)
        #expect(try await copy.check().issueCount == 0)
    }

    @Test func erasurePolicySurvivesAMissingDerivedHead() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let row = try await f.db.commit([
            .create(kind: "note", content: Content(title: "Private", text: "Before erasure"))
        ], reason: "seed")[0]
        let archive = f.dir.appendingPathComponent("old")
        try await f.db.export(to: archive)
        try await f.db.setTrashed(row.ref, true)
        let plan = try await f.db.previewEmptyTrash()
        try await f.db.emptyTrash(confirming: plan)
        try await f.db.removeSyntheticMarkerHead()
        let inspected = try Library(inspecting: f.file)
        #expect(try await inspected.check().issueCount > 0)
        let policy = try await inspected.memoryRestrictions()
        #expect(policy.objects.contains(row.id))
        let copy = try await Library.restore(from: archive, to: f.dir.appendingPathComponent("copy"))
        #expect(try await copy.carryForward([policy]) == 1)
        #expect(await copy.resolve(row.ref, as: .selection([row.ref])) == .unavailable)
        #expect(try await copy.read(row.ref) == row)
        #expect(try await inspected.check().issueCount > 0)
    }
}

private extension Library {
    func removeSyntheticMarkerHead() throws {
        try db.run("DELETE FROM heads WHERE kind=?", [.text(ErasureMarker.kind)])
    }

    func abortRecoveryWrite(for object: UUID) throws {
        try db.script("""
            CREATE TEMP TRIGGER synthetic_failure BEFORE INSERT ON main.revisions
            WHEN NEW.object='\(object.uuidString)' BEGIN SELECT RAISE(ABORT, 'synthetic fault'); END;
            """)
    }

    func removeRecoveryFault() throws { try db.script("DROP TRIGGER temp.synthetic_failure") }
}
