import Foundation
import LifeCore
import Synchronization

/// Persisted raw values are part of the v1 portable format.
public enum RunState: String, Sendable, Codable, CaseIterable {
    case queued, awaitingApproval, running, waitingExternal, paused, failed, partial, completed, cancelled, reconciling

    public var isTerminal: Bool {
        switch self {
        case .completed, .failed, .partial, .cancelled: true
        default: false
        }
    }

    public func permits(_ next: Self) -> Bool {
        switch self {
        case .queued: [.awaitingApproval, .paused, .cancelled, .failed].contains(next)
        case .awaitingApproval: [.running, .paused, .cancelled, .failed].contains(next)
        case .running:
            [.waitingExternal, .paused, .cancelled, .failed, .partial, .completed, .reconciling].contains(next)
        case .waitingExternal: [.running, .reconciling, .failed, .cancelled].contains(next)
        case .paused: [.awaitingApproval, .cancelled, .failed].contains(next)
        case .reconciling: [.completed, .partial, .failed].contains(next)
        case .completed, .failed, .partial, .cancelled: false
        }
    }
}

/// An in-memory, single-use approval request. It has no decoder and cannot be restored from a backup.
public struct ReviewTicket: Identifiable, Hashable, Sendable {
    public let id: UUID
    public let inputs: [Reference]
    public let modelName: String
    public let maxBytes: Int
    public let expires: Date
}

public struct ReviewOutcome: Sendable {
    public let run: Record
    public let review: Record
    public let artifact: Record
}

/// Serializes revocation with the database's *last* pre-commit check, including task cancellation.
/// Reaching .committing is the point of no return. A later revocation cannot undo that write.
final class ReviewPermit: Sendable {
    private enum Phase { case valid, revoked, committing }
    private let phase = Mutex<Phase>(.valid)
    private let expires: Date
    private let deadline: ContinuousClock.Instant
    private let parent: ReviewPermit?
    private let wake: ControlWakeGuard?

    init(expires: Date, parent: ReviewPermit? = nil, wake: ControlWakeGuard? = nil) {
        self.parent = parent
        self.wake = wake
        self.expires = expires
        let local = ContinuousClock.now.advanced(by: .seconds(expires.timeIntervalSinceNow))
        deadline = min(local, parent?.deadline ?? local)
    }

    func waitForDeadline() async throws {
        try await ContinuousClock().sleep(until: deadline)
    }

    @discardableResult
    func revoke() -> Bool {
        phase.withLock { state in
            guard state != .committing else { return false }
            state = .revoked
            return true
        }
    }

    func check(seal: Bool = false) throws {
        try phase.withLock { state in
            guard state == .valid, !Task.isCancelled, wake?.valid != false else { throw ReviewError.revoked }
            try parent?.check()
            guard Date.now < expires, .now < deadline else { throw ReviewError.expired }
            if seal { state = .committing }
        }
    }
}
