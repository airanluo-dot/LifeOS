import Foundation
import LifeCore

/// A host-side operation identity. The payload itself is never stored in the audit journal.
/// The caller previews the exact payload and destination before requesting approval.
public struct EffectIntent: Sendable, Equatable, Encodable {
    public let id: UUID
    public let subject: UUID
    public let purpose: String
    public let tool: String
    public let destination: URL
    public let inputs: [Reference]
    public let fields: [String]
    public let payloadDigest: String
    public let payloadBytes: Int

    public init(id: UUID, subject: UUID, purpose: String, tool: String, destination: URL,
                inputs: [Reference], fields: [String], payload: Data) throws {
        guard let parts = URLComponents(url: destination, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", parts.host?.isEmpty == false, parts.user == nil,
              parts.password == nil, parts.query == nil, parts.fragment == nil,
              destination.baseURL == nil, destination.absoluteString.utf8.count <= 2048,
              !purpose.isEmpty, purpose.utf8.count <= 256, !tool.isEmpty, tool.utf8.count <= 128,
              (1...64).contains(inputs.count), inputs.count == Set(inputs).count,
              inputs.allSatisfy({ $0.revision != nil }),
              !fields.isEmpty, fields.count <= 32, Set(fields).count == fields.count,
              fields.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 128 }),
              !payload.isEmpty, payload.count <= 8_388_608
        else { throw EffectError.invalid }
        self.id = id
        self.subject = subject
        self.purpose = purpose
        self.tool = tool
        self.destination = destination
        self.inputs = inputs
        self.fields = fields
        self.payloadDigest = digest(payload)
        self.payloadBytes = payload.count
    }

    public func fingerprint() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return digest(try encoder.encode(self))
    }
}

public enum EffectError: String, Sendable, Error {
    case invalid, needsApproval, duplicate, changed, pendingReconciliation, wrongReceipt
}

public struct EffectRequest: Sendable {
    public let intent: EffectIntent
    public let expires: Date
    fileprivate let audit: Reference
}

public struct EffectReservation: Sendable, Equatable {
    public let idempotencyKey: UUID
    public let fingerprint: String
}

/// A transport-independent write-ahead journal. No network, payments or OS settings access.
/// An actual transport would require separate authorization, sandbox capabilities and testing.
public actor EffectJournal {
    private let library: Library
    private struct Entry {
        let proposal: EffectRequest
        let permit: ReviewPermit
        var approved = false
    }
    private var entries: [UUID: Entry] = [:]
    private var reserving: [UUID: ReviewPermit] = [:]
    private static let purpose = "lifeos.effect.v1"

    public init(library: Library) { self.library = library }

    public func propose(_ intent: EffectIntent) async throws -> EffectRequest {
        guard intent.inputs.allSatisfy({ $0.library == library.id }) else { throw EffectError.invalid }
        let expires = Date.now.addingTimeInterval(300)
        let audit = Content(
            title: "Operation approval",
            links: intent.inputs,
            fields: [
                "task": Self.purpose, "subject": intent.subject.uuidString,
                "fingerprint": try intent.fingerprint(), "state": RunState.awaitingApproval.rawValue,
                "expiresMS": String(Int64(expires.timeIntervalSince1970 * 1000))
            ]
        )
        let records: [Record]
        do {
            records = try await library.commit(
                [.create(id: intent.id, kind: "approval", space: .restricted, content: audit)],
                reason: "effect.requested"
            )
        } catch LibraryError.conflict { throw EffectError.duplicate }
        guard let created = records.first else { throw EffectError.invalid }
        let proposal = EffectRequest(intent: intent, expires: expires, audit: created.ref)
        entries[intent.id] = Entry(proposal: proposal, permit: ReviewPermit(expires: expires))
        return proposal
    }

    public func decide(_ proposal: EffectRequest, approve: Bool) async throws {
        let id = proposal.intent.id
        guard var entry = entries[id], entry.proposal.audit == proposal.audit,
              entry.proposal.intent == proposal.intent, !entry.approved else { throw EffectError.needsApproval }
        if !approve {
            try await revoke(id)
            return
        }
        try entry.permit.check()
        entry.approved = true
        entries[id] = entry
    }

    /// Reserve at most once, immediately before dispatch. A crash from this point on
    /// requires a receipt lookup, even if no packet was transmitted.
    public func reserve(_ actual: EffectIntent) async throws -> EffectReservation {
        guard let entry = entries[actual.id], entry.approved else {
            let ref = Reference(library: library.id, object: actual.id)
            if let audit = try? await library.read(ref),
               audit.content.fields["task"] == Self.purpose,
               audit.content.fields["state"] == RunState.reconciling.rawValue {
                throw EffectError.pendingReconciliation
            }
            throw EffectError.needsApproval
        }
        guard entry.proposal.intent == actual,
              try entry.proposal.intent.fingerprint() == actual.fingerprint() else {
            try await revoke(actual.id)
            throw EffectError.changed
        }
        let permit = entry.permit
        try permit.check()
        entries[actual.id] = nil
        reserving[actual.id] = permit
        defer { reserving[actual.id] = nil }
        let audit = try await library.read(entry.proposal.audit)
        var content = audit.content
        content.fields["state"] = RunState.reconciling.rawValue
        content.fields["approval"] = "oneAttempt"
        try await library.commit(
            [.revise(base: audit.ref, content: content)], reason: "effect.reserved",
            validating: actual.inputs, beforeCommit: { try permit.check(seal: true) }
        )
        return EffectReservation(idempotencyKey: actual.id, fingerprint: try actual.fingerprint())
    }

    /// Stop a pending operation. A committed reservation is explicitly irreversible here.
    public func revoke(_ id: UUID) async throws {
        if let inFlight = reserving[id] {
            guard inFlight.revoke() else { throw EffectError.pendingReconciliation }
        } else if let entry = entries.removeValue(forKey: id) {
            entry.permit.revoke()
        } else {
            throw EffectError.needsApproval
        }
        let audit = try await library.read(Reference(library: library.id, object: id))
        guard audit.content.fields["state"] == RunState.awaitingApproval.rawValue else {
            throw EffectError.pendingReconciliation
        }
        var content = audit.content
        content.fields["state"] = RunState.cancelled.rawValue
        content.fields["approval"] = "denied"
        try await library.commit([.revise(base: audit.ref, content: content)], reason: "effect.denied")
    }

    /// Called by the trusted host only after independently checking the provider's receipt.
    /// A missing or mismatched receipt never becomes a success, and does not issue a new permit.
    @discardableResult
    public func reconcile(id: UUID, fingerprint: String, confirmed: Bool, receipt: Data) async throws -> Record {
        let audit = try await library.read(Reference(library: library.id, object: id))
        guard audit.kind == "approval", audit.space == .restricted, audit.content.fields["task"] == Self.purpose,
              audit.content.fields["fingerprint"] == fingerprint, !receipt.isEmpty, receipt.count <= 65_536 else {
            throw EffectError.wrongReceipt
        }
        let status = confirmed ? RunState.completed.rawValue : RunState.failed.rawValue
        let receiptHash = digest(receipt)
        if audit.content.fields["state"] == status, audit.content.fields["receiptDigest"] == receiptHash {
            return audit
        }
        guard audit.content.fields["state"] == RunState.reconciling.rawValue else { throw EffectError.wrongReceipt }
        var content = audit.content
        content.fields["state"] = status
        content.fields["receiptDigest"] = receiptHash
        let results = try await library.commit(
            [.revise(base: audit.ref, content: content)], reason: "effect.reconciled"
        )
        guard let record = results.first else { throw EffectError.invalid }
        return record
    }
}
