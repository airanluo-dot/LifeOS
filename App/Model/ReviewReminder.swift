import Foundation
import LifeCore
import LifeAgent
import Observation

/// One opt-in monitor per open library. A trigger only creates an approval request.
@MainActor @Observable
final class ReviewReminder {
    private(set) var active: Record?
    private(set) var pending: ReviewTicket?
    private(set) var issue: String?
    private(set) var busy = false
    private var schedule: ReviewSchedule?
    private var generation = UUID()

    func create(_ inputs: [Reference], trigger: ReviewTrigger, in session: OpenLibrary) async throws -> Record {
        guard active == nil, !busy else { throw ReviewError.busy }
        busy = true
        defer { busy = false }
        let engine = ReviewSchedule(library: session.store)
        let definition = try await engine.register(inputs: inputs, trigger: trigger, maxBytes: 131_072)
        session.changed()
        try await start(engine, definition, in: session)
        return definition
    }

    func resume(_ record: Record, in session: OpenLibrary) async throws {
        guard active == nil, !busy else { throw ReviewError.busy }
        busy = true
        defer { busy = false }
        try await start(ReviewSchedule(library: session.store), record, in: session)
    }

    private func start(_ engine: ReviewSchedule, _ record: Record, in session: OpenLibrary) async throws {
        for ref in record.content.links {
            _ = try await session.store.excerpt(ref, as: .selection(record.content.links))
        }
        try await engine.arm(record.ref)
        generation = UUID()
        schedule = engine
        issue = nil
        active = record
    }

    func tick(in session: OpenLibrary, atMS: Int64 = Int64(Date.now.timeIntervalSince1970 * 1000)) async {
        guard let schedule, let rule = active, !busy else { return }
        if let pending, pending.expires > .now { return }
        busy = true
        let token = generation
        defer { busy = false }
        do {
            let ticket = try await schedule.poll(atMS: atMS)
            let updated = try await session.store.latest(rule.ref)
            guard token == generation else { return }
            if let previous = pending { session.liveRuns.remove(previous.id) }
            pending = ticket
            if let ticket { session.liveRuns.insert(ticket.id) }
            if updated.ref != rule.ref || ticket != nil { session.changed() }
            active = updated
        } catch is CancellationError { }
        catch {
            guard token == generation else { return }
            issue = userMessage(error)
            try? await stop(in: session)
        }
    }

    func approve(_ ticket: ReviewTicket, in session: OpenLibrary, read: Bool, draft: Bool) async throws -> ReviewOutcome {
        guard let schedule, ticket == pending, !busy else { throw ReviewError.approvalRequired }
        busy = true
        defer {
            busy = false
            session.liveRuns.remove(ticket.id)
            if pending == ticket { pending = nil }
            session.changed()
        }
        return try await schedule.approve(ticket, read: read, draft: draft, send: false)
    }

    func stop(in session: OpenLibrary) async throws {
        generation = UUID()
        let engine = schedule
        if let pending { session.liveRuns.remove(pending.id) }
        active = nil
        pending = nil
        schedule = nil
        defer { session.changed() }
        try await engine?.disarm()
    }
}
