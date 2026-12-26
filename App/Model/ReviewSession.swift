import Foundation
import LifeAgent
import LifeCore
import Observation

enum ReviewProvider: String, CaseIterable, Identifiable, Sendable {
    case sources
    #if canImport(FoundationModels)
    case apple
    #endif
    var id: String { rawValue }

    var title: String {
        switch self {
        case .sources: tr("Compare source text · No language model")
        #if canImport(FoundationModels)
        case .apple: tr("Apple Foundation Models · On device")
        #endif
        }
    }

    func engine(for library: Library) -> ReviewEngine {
        switch self {
        case .sources: ReviewEngine(library: library)
        #if canImport(FoundationModels)
        case .apple: ReviewEngine(library: library, model: AppleReviewModel())
        #endif
        }
    }
}

extension RunState {
    var title: String {
        switch self {
        case .queued: tr("Queued")
        case .awaitingApproval: tr("Awaiting approval")
        case .running: tr("Running")
        case .waitingExternal: tr("Waiting for a result")
        case .paused: tr("Paused")
        case .failed: tr("Failed")
        case .partial: tr("Partially complete")
        case .completed: tr("Completed")
        case .cancelled: tr("Cancelled")
        case .reconciling: tr("Awaiting confirmation")
        }
    }
}

@MainActor
@Observable
final class ReviewSession {
    enum Phase { case idle, preparing, awaiting, running, stopping }

    private(set) var phase = Phase.idle
    private(set) var ticket: ReviewTicket?
    private(set) var excerpts: [Excerpt] = []
    private var engine: ReviewEngine?
    private var scheduled = false
    private var attempt = UUID()
    private var session: OpenLibrary?
    var isActive: Bool { phase != .idle }
    var inputBytes: Int { excerpts.reduce(0) { $0 + $1.text.utf8.count } }

    /// The host previews the same projection that will be given to the engine on approval.
    /// No transcript context, title, original file, or unselected neighbor is passed to the provider.
    func prepare(_ inputs: [Reference], in session: OpenLibrary, using provider: ReviewProvider, request: ReviewTicket? = nil) async throws {
        guard !isActive, (1...64).contains(inputs.count) else { throw ReviewError.invalidScope }
        if let request {
            guard request == session.reminder.pending, request.inputs == inputs, provider == .sources
            else { throw ReviewError.invalidScope }
        }
        let id = UUID()
        attempt = id
        phase = .preparing
        self.session = session
        let engine = provider.engine(for: session.store)
        do {
            var previews: [Excerpt] = []
            var size = 0
            for ref in inputs {
                try Task.checkCancellation()
                guard id == attempt else { throw CancellationError() }
                let excerpt: Excerpt
                do { excerpt = try await session.store.excerpt(ref, as: .selection(inputs)) }
                catch { throw WorkspaceError.disallowed }
                guard !excerpt.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw ReviewError.missingText
                }
                size += excerpt.text.utf8.count
                guard size <= 131_072 else { throw ReviewError.overBudget }
                previews.append(excerpt)
            }
            let ticket: ReviewTicket
            if let request {
                guard request == session.reminder.pending, request.expires > .now else {
                    throw ReviewError.approvalRequired
                }
                ticket = request
            } else { ticket = try await engine.prepare(inputs: inputs) }
            session.changed()
            guard id == attempt, !Task.isCancelled, size <= ticket.maxBytes else {
                if request != nil { try await session.reminder.stop(in: session) }
                else { try await engine.revoke(ticket.id) }
                session.changed()
                if size > ticket.maxBytes { throw ReviewError.overBudget }
                throw CancellationError()
            }
            scheduled = request != nil
            self.engine = engine
            self.ticket = ticket
            session.liveRuns.insert(ticket.id)
            self.excerpts = previews
            phase = .awaiting
        } catch {
            if id == attempt { reset() }
            throw error
        }
    }

    func approve(read: Bool, draft: Bool) async throws -> ReviewOutcome {
        guard phase == .awaiting, let session, let ticket, let engine else {
            throw ReviewError.approvalRequired
        }
        let id = attempt
        phase = .running
        defer {
            session.changed()
            if attempt == id { reset() }
        }
        if scheduled {
            return try await session.reminder.approve(ticket, in: session, read: read, draft: draft)
        }
        return try await engine.approve(ticket, read: read, draft: draft, send: false)
    }

    func revoke() async throws {
        guard phase != .idle, phase != .stopping else { return }
        let ticket = ticket, engine = engine, current = session
        attempt = UUID()
        phase = .stopping
        defer {
            current?.changed()
            reset()
        }
        if scheduled, let current { try await current.reminder.stop(in: current) }
        else if let ticket, let engine { try await engine.revoke(ticket.id) }
    }

    private func reset() {
        if let ticket { session?.liveRuns.remove(ticket.id) }
        scheduled = false
        engine = nil
        ticket = nil
        excerpts = []
        session = nil
        phase = .idle
    }
}
