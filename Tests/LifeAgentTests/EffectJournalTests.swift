import Foundation
import LifeCore
import LifeAgent
import Testing

@Suite("External effect journal without transport")
struct EffectJournalTests {
    private func request(_ f: ReviewFixture, id: UUID = UUID(), host: String = "a.example.invalid",
                         payload: String = "synthetic", tool: String = "send", inputs: [Reference]? = nil) throws -> EffectIntent {
        let url = try #require(URL(string: "https://\(host)/deliver"))
        return try EffectIntent(
            id: id, subject: f.claim.id, purpose: "test", tool: tool, destination: url,
            inputs: inputs ?? f.inputs, fields: ["text"], payload: Data(payload.utf8)
        )
    }

    @Test func changedTargetDataScopeAndToolInvalidateApproval() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let ledger = EffectJournal(library: f.library)
        for i in 0..<4 {
            let original = try request(f)
            let proposal = try await ledger.propose(original)
            try await ledger.decide(proposal, approve: true)
            let actual: EffectIntent
            switch i {
            case 0: actual = try request(f, id: original.id, host: "b.example.invalid")
            case 1: actual = try request(f, id: original.id, payload: "changed")
            case 2: actual = try request(f, id: original.id, inputs: [f.audio.ref])
            default: actual = try request(f, id: original.id, tool: "other")
            }
            await #expect(throws: EffectError.changed) { try await ledger.reserve(actual) }
            await #expect(throws: EffectError.needsApproval) { try await ledger.reserve(original) }
            let audit = try await f.library.read(Reference(library: f.library.id, object: original.id))
            #expect(audit.content.fields["state"] == "cancelled")
        }
    }

    @Test func declinedCannotBeReplayedByDifferentTool() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let ledger = EffectJournal(library: f.library)
        let intent = try request(f)
        let proposal = try await ledger.propose(intent)
        try await ledger.decide(proposal, approve: false)
        await #expect(throws: EffectError.needsApproval) { try await ledger.reserve(intent) }
        let other = try request(f, id: intent.id, tool: "other")
        await #expect(throws: EffectError.duplicate) { try await ledger.propose(other) }
        await #expect(throws: EffectError.needsApproval) { try await ledger.reserve(other) }
    }

    @Test func lostReceiptSurvivesCleanRestoreAndRequiresReconciliation() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let ledger = EffectJournal(library: f.library)
        let intent = try request(f)
        let proposal = try await ledger.propose(intent)
        try await ledger.decide(proposal, approve: true)
        let reservation = try await ledger.reserve(intent)
        #expect(reservation.idempotencyKey == intent.id)
        await #expect(throws: EffectError.pendingReconciliation) { try await ledger.reserve(intent) }
        let archive = f.directory.appendingPathComponent("backup")
        try await f.library.export(to: archive)
        let clean = try await Library.restore(from: archive, to: f.directory.appendingPathComponent("restored.sqlite"))
        let recovered = EffectJournal(library: clean)
        await #expect(throws: EffectError.pendingReconciliation) { try await recovered.reserve(intent) }
        await #expect(throws: EffectError.duplicate) { try await recovered.propose(intent) }
        let receipt = Data("fixture receipt, no side effects".utf8)
        await #expect(throws: EffectError.wrongReceipt) {
            try await recovered.reconcile(id: intent.id, fingerprint: "unrelated", confirmed: true, receipt: receipt)
        }
        let first = try await recovered.reconcile(id: intent.id, fingerprint: reservation.fingerprint,
                                                  confirmed: true, receipt: receipt)
        let duplicate = try await recovered.reconcile(id: intent.id, fingerprint: reservation.fingerprint,
                                                      confirmed: true, receipt: receipt)
        #expect(first == duplicate)
        #expect(first.content.fields["state"] == "completed")
        #expect(!String(decoding: try JSONEncoder().encode(first), as: UTF8.self).contains("fixture receipt"))
        await #expect(throws: EffectError.needsApproval) { try await recovered.reserve(intent) }
    }

    @Test func concurrentReservationAndSourceExclusion() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let ledger = EffectJournal(library: f.library)
        let intent = try request(f)
        try await ledger.decide(ledger.propose(intent), approve: true)
        async let first = try? ledger.reserve(intent)
        async let second = try? ledger.reserve(intent)
        let results = await [first, second]
        #expect(results.compactMap { $0 }.count == 1)

        let next = try request(f)
        try await ledger.decide(ledger.propose(next), approve: true)
        var excluded = f.claim.content
        excluded.fields["memory"] = "excluded"
        try await f.library.commit([.revise(base: f.claim.ref, content: excluded)], reason: "withdraw")
        await #expect(throws: LibraryError.unavailable) { try await ledger.reserve(next) }
        await #expect(throws: EffectError.needsApproval) { try await ledger.reserve(next) }
    }

    @Test func ambiguousOutcomeCannotReturnToRunning() {
        #expect(RunState.running.permits(.reconciling))
        #expect(!RunState.reconciling.permits(.running))
        #expect(!RunState.reconciling.permits(.queued))
        for status in RunState.allCases where status.isTerminal {
            #expect(RunState.allCases.allSatisfy { !status.permits($0) })
        }
    }
}
