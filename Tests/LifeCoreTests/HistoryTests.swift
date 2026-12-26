import Foundation
import Testing
@testable import LifeCore

@Suite("History and index recovery")
struct HistoryTests {
    @Test func revisedEvidenceOnlyFlagsRelevantConclusions() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let sample = try await SampleLibrary.populate(f.db)
        let audio = sample[0], claim = sample[4]
        let first = audio.content.fragments[0], second = audio.content.fragments[1]
        let unrelated = try await f.db.commit([.create(kind: "plan", content:
            Content(title: "First only", links: [audio.ref(first.id)]))], reason: "plan")[0]
        var c = audio.content
        c.fragments = [Fragment(id: second.id, quote: "先试两周，然后再决定", anchor: second.anchor), first]
        c.text = c.fragments.map(\.quote).joined(separator: "\n")
        let updated = try await f.db.commit([.revise(base: audio.ref, content: c)], reason: "correction")[0]
        let diff = try await f.db.compare(audio.ref, updated.ref)
        #expect(diff.changed == [second.id])
        #expect(diff.reordered)
        #expect(diff.textChanged)
        #expect(!diff.originalChanged)
        let affected = try await f.db.affectedByRevision(updated.ref)
        #expect(affected == [claim.ref])
        #expect(!affected.contains(unrelated.ref))
        let mapping = try await f.db.relocate(audio.ref(second.id))
        #expect(mapping.status == .changed)
        #expect(mapping.candidates == [updated.ref(second.id)])
        #expect(try await f.db.relocate(audio.ref(first.id)).status == .reliable)
        c.fragments.reverse()
        let reordered = try await f.db.commit([.revise(base: updated.ref, content: c)], reason: "display order")[0]
        #expect(try await f.db.affectedByRevision(reordered.ref).isEmpty)
    }

    @Test func recordedAndValidTimeAreIndependent() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        var body = Content(title: "Study", text: "Wednesday", occurredMS: 1000, timeZone: "Asia/Shanghai",
                           validFromMS: 500, validUntilMS: 1500, knownMS: 1200, precision: "day", uncertaintyMS: 20)
        let prior = try await f.db.commit([.create(kind: "decision", content: body)], reason: "new")[0]
        // Do not rely on wall-clock tick granularity.
        try await Task.sleep(for: .milliseconds(10))
        body.text = "Saturday"
        let corrected = try await f.db.commit([.revise(base: prior.ref, content: body)], reason: "correction")[0]
        let historical = TimeQuery(recordedThroughMS: prior.recordedMS, validAtMS: 750, occurred: 1010..<1030)
        #expect(try await f.db.timeSlice(historical).map(\.ref) == [prior.ref])
        #expect(try await f.db.timeSlice(TimeQuery(validAtMS: 750)).map(\.ref) == [corrected.ref])
        #expect(try await f.db.timeSlice(TimeQuery(validAtMS: 1500)).isEmpty)
        #expect(try await f.db.timeSlice(TimeQuery(occurred: 1021..<1030)).isEmpty)
        await #expect(throws: LibraryError.unavailable) {
            try await f.db.timeSlice(historical, as: .selection([prior.ref]))
        }
    }

    @Test func readOnlyCheckAndRepairPreserveSources() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let sample = try await SampleLibrary.populate(f.db)
        let readOnly = try Library(inspecting: f.file)
        #expect(try await readOnly.check().issueCount == 0)
        await #expect(throws: StoreFailure.self) {
            try await readOnly.commit([.create(kind: "note", content: Content(title: "denied"))], reason: "change")
        }
        let raw = try Database(url: f.file)
        try raw.run("DELETE FROM edges WHERE object=?", [.id(sample[5].id)])
        let initial = try await readOnly.check()
        #expect(initial.issues.map(\.code) == ["index.relation"])
        let recovery = f.dir.appendingPathComponent("Recovery")
        let repaired = try await f.db.repairIndexes(recoveryPoint: recovery)
        #expect(repaired.issueCount == 0)
        #expect(try Library.preview(from: recovery).versions == sample.count)
        #expect(try await readOnly.neighbors(sample[4].ref).count == 2)
        try raw.run("UPDATE revisions SET checksum='bad' WHERE object=?", [.id(sample[0].id)])
        #expect(try await readOnly.check().issueCount > 0)
        await #expect(throws: LibraryError.corrupt) {
            try await f.db.repairIndexes(recoveryPoint: f.dir.appendingPathComponent("No"))
        }
    }
}
