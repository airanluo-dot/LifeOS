import Foundation
import LifeCore

/// Trusted host boundary for one library and one explicitly chosen provider.
/// Each ticket is authorized exactly once. Neither a URL nor a restored run is a grant.
public actor ReviewEngine {
    private struct Pending {
        let ticket: ReviewTicket
        let run: Record
        let permit: ReviewPermit
    }

    private struct Active {
        let permit: ReviewPermit
        let job: Task<ReviewOutcome, Error>
    }

    private let library: Library
    private let model: (any LocalReviewModel)?
    private let batch: BatchContext?
    private var pending = [UUID: Pending]()
    private var active = [UUID: Active]()
    private var preparing = 0
    private static let purpose = "lifeos.local-review.v1"

    public init(library: Library, model: (any LocalReviewModel)? = nil) {
        self.library = library
        self.model = model
        self.batch = nil
    }

    struct BatchContext: Sendable {
        let parent: UUID
        let step: UUID
        let agent: UUID
        let permit: ReviewPermit
    }

    init(library: Library, model: (any LocalReviewModel)?, batch: BatchContext) {
        self.library = library
        self.model = model
        self.batch = batch
    }

    /// Does not read excerpt text or contact a model. The host displays the returned fixed
    /// inputs, provider, budget and expiration before collecting the owner's decision.
    public func prepare(inputs: [Reference], maxBytes: Int = 131_072, validFor: TimeInterval = 600) async throws -> ReviewTicket {
        try await prepare(inputs: inputs, maxBytes: maxBytes, validFor: validFor, schedule: nil)
    }

    struct ScheduleAdvance: Sendable {
        let base: Reference
        let next: Content
        let check: @Sendable () throws -> Void
    }

    func prepare(inputs: [Reference], maxBytes: Int, validFor: TimeInterval,
                 schedule: ScheduleAdvance?) async throws -> ReviewTicket {
        guard (1...64).contains(inputs.count), Set(inputs).count == inputs.count,
              inputs.allSatisfy({ $0.library == library.id && $0.revision != nil }),
              validFor.isFinite, (0...3_600).contains(validFor), validFor > 0
        else { throw ReviewError.invalidScope }
        let limit = min(maxBytes, model?.maxInputBytes ?? 131_072, 131_072)
        guard limit > 0 else { throw ReviewError.overBudget }
        guard pending.count + preparing < 32 else { throw ReviewError.busy }
        preparing += 1
        defer { preparing -= 1 }
        let ticket = ReviewTicket(id: UUID(), inputs: inputs,
                                  modelName: model?.name ?? "LifeOS · Source comparison",
                                  maxBytes: limit, expires: .now.addingTimeInterval(validFor))
        let permit = ReviewPermit(expires: ticket.expires, parent: batch?.permit)
        var fields = [
            "task": Self.purpose, "state": RunState.awaitingApproval.rawValue, "model": ticket.modelName,
            "location": "device", "read": "pending", "draft": "pending", "send": "denied",
            "maxBytes": String(limit), "inputCount": String(inputs.count), "externalCalls": "0",
            "expiresMS": String(Int64(ticket.expires.timeIntervalSince1970 * 1000)),
            "tokens": "unknown", "cost": "unknown", "scope": "selectedTextOnly"
        ]
        if let batch {
            fields["parentID"] = batch.parent.uuidString
            fields["stepID"] = batch.step.uuidString
            fields["agentID"] = batch.agent.uuidString
        }
        if let schedule { fields["scheduleID"] = schedule.base.object.uuidString }
        let content = Content(title: localized("复核所选证据", "Review selected evidence"), links: inputs, fields: fields)
        var commands = [Change.create(id: ticket.id, kind: "run", content: content)]
        if let schedule {
            var next = schedule.next
            next.fields["lastRunID"] = ticket.id.uuidString
            commands.append(.revise(base: schedule.base, content: next))
        }
        let run: Record
        do {
            let records = try await library.commit(
                commands, reason: "review.requested", validating: schedule == nil ? [] : inputs,
                beforeCommit: schedule?.check
            )
            guard let first = records.first else { throw ReviewError.persistence }
            run = first
        } catch LibraryError.invalidLink, LibraryError.unavailable, LibraryError.invalidAnchor { throw ReviewError.inaccessible }
          catch let error as ReviewError { throw error }
          catch LibraryError.conflict where schedule != nil { throw ReviewError.approvalRequired }
          catch { throw ReviewError.persistence }
        pending[ticket.id] = Pending(ticket: ticket, run: run, permit: permit)
        if Task.isCancelled {
            try await Task { try await self.revoke(ticket.id) }.value
            throw ReviewError.revoked
        }
        return ticket
    }

    /// The first supported task is read-selected-text → write-one-local-draft.
    /// Sending is never an available capability, even if a caller passes true.
    public func approve(_ ticket: ReviewTicket, read: Bool, draft: Bool, send: Bool) async throws -> ReviewOutcome {
        guard let request = pending[ticket.id], request.ticket == ticket else { throw ReviewError.approvalRequired }
        if !read || !draft || send {
            pending[ticket.id] = nil
            request.permit.revoke()
            let error: ReviewError = send ? .sendingDisabled : .approvalDeclined
            _ = try await update(request.run, to: .cancelled, fields: [
                "read": "denied", "draft": "denied", "error": error.rawValue
            ])
            throw error
        }
        guard active.count < 2 else { throw ReviewError.busy }
        pending[ticket.id] = nil
        let permit = request.permit
        let job = Task { try await self.execute(request) }
        active[ticket.id] = Active(permit: permit, job: job)
        defer { active[ticket.id] = nil }
        return try await withTaskCancellationHandler {
            do {
                return try await job.value
            } catch {
                let issue: ReviewError
                if let known = error as? ReviewError { issue = known }
                else if error is CancellationError { issue = .revoked }
                else { issue = .persistence }
                // The caller may already be cancelled. Finish the audit write in a new task.
                try await Task { try await self.stop(ticket.id, issue: issue) }.value
                throw issue
            }
        } onCancel: {
            if permit.revoke() { job.cancel() }
        }
    }

    public func revoke(_ runID: UUID) async throws {
        if let request = pending.removeValue(forKey: runID) {
            request.permit.revoke()
            _ = try await update(request.run, to: .cancelled, fields: [
                "read": "denied", "draft": "denied", "error": ReviewError.approvalDeclined.rawValue
            ])
            return
        }
        guard let current = active[runID], current.permit.revoke() else { throw ReviewError.alreadyFinished }
        current.job.cancel()
        try await stop(runID, issue: .revoked)
    }

    /// No restoration of approval. Invoke explicitly for an interrupted local run after a restart.
    /// The pinned base prevents accidentally pausing a run that has already advanced.
    @discardableResult
    public func pauseInterrupted(_ base: Reference) async throws -> Record {
        guard base.revision != nil, base.fragment == nil,
              active[base.object] == nil, pending[base.object] == nil
        else { throw ReviewError.busy }
        let run = try await library.read(base)
        guard run.kind == "run", run.content.fields["task"] == Self.purpose else { throw ReviewError.invalidScope }
        return try await update(run, to: .paused, fields: ["read": "expired", "draft": "expired"])
    }

    private func execute(_ request: Pending) async throws -> ReviewOutcome {
        let ticket = request.ticket
        let permit = request.permit
        try permit.check()
        let started = try await update(
            request.run, to: .running,
            fields: ["read": "approved", "draft": "approved", "approval": ticket.id.uuidString, "action": "project"],
            validating: ticket.inputs, permit: permit
        )
        var projected = [ReviewInput]()
        var bytes = 0
        let scope = Access.selection(ticket.inputs)
        for ref in ticket.inputs {
            try permit.check()
            let item: Excerpt
            do { item = try await library.excerpt(ref, as: scope) }
            catch { throw ReviewError.inaccessible }
            guard item.ref == ref else { throw ReviewError.inaccessible }
            guard !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ReviewError.missingText
            }
            bytes += item.text.utf8.count
            guard bytes <= ticket.maxBytes else { throw ReviewError.overBudget }
            projected.append(ReviewInput(index: projected.count + 1, kind: item.kind, text: item.text))
        }
        try permit.check()
        // Recheck the complete selection in a single snapshot before handing any text to the model.
        var activity = started.content
        activity.fields["action"] = model == nil ? "compare" : "infer"
        activity.fields["bytes"] = String(bytes)
        let running: Record
        do {
            let records = try await library.commit(
                [.revise(base: started.ref, content: activity)], author: "agent.local",
                reason: "review.inputsChecked", validating: ticket.inputs,
                beforeCommit: { try permit.check() }
            )
            guard let first = records.first else { throw ReviewError.persistence }
            running = first
        } catch LibraryError.unavailable { throw ReviewError.inaccessible }
        try permit.check()
        let observations: [ModelFinding]
        if let model {
            guard projected.contains(where: \.isSource) else { throw ReviewError.missingEvidence }
            guard model.name == ticket.modelName, model.maxInputBytes >= ticket.maxBytes else {
                throw ReviewError.approvalRequired
            }
            observations = try await Self.assess(model, inputs: projected, permit: permit)
            try permit.check()
            try ReviewPrompt.validate(observations, inputs: projected)
        } else {
            observations = []
        }
        let report = SourceReview(inputs: projected, observations: observations)
        try permit.check()
        return try await publish(report, ticket: ticket, run: running, bytes: bytes, permit: permit)
    }

    /// Limit the host's wait even when a third-party local model ignores cancellation.
    /// The abandoned provider retains no authority, database or callback into the host.
    private static func assess(_ model: any LocalReviewModel, inputs: [ReviewInput],
                               permit: ReviewPermit) async throws -> [ModelFinding] {
        typealias Reply = Result<[ModelFinding], ReviewError>
        let (stream, result) = AsyncStream<Reply>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let call = Task {
            do {
                try permit.check()
                let findings = try await model.assess(inputs)
                result.yield(.success(findings))
            } catch is CancellationError { result.yield(.failure(.revoked)) }
              catch ReviewError.revoked { result.yield(.failure(.revoked)) }
              catch ReviewError.expired { result.yield(.failure(.expired)) }
              catch ReviewError.unavailable { result.yield(.failure(.unavailable)) }
              catch ReviewError.overBudget { result.yield(.failure(.overBudget)) }
              catch { result.yield(.failure(.modelFailed)) } // No provider error strings enter the journal.
        }
        let timer = Task {
            do {
                try await permit.waitForDeadline()
                result.yield(.failure(.expired))
            } catch { /* The model returned first. */ }
        }
        defer {
            result.finish()
            timer.cancel()
            call.cancel()
        }
        for await reply in stream {
            try permit.check()
            return try reply.get()
        }
        throw ReviewError.revoked
    }

    private func publish(_ report: SourceReview, ticket: ReviewTicket, run: Record,
                         bytes: Int, permit: ReviewPermit) async throws -> ReviewOutcome {
        let reviewRef = Reference(library: library.id, object: UUID(), revision: UUID())
        let artifactRef = Reference(library: library.id, object: UUID(), revision: UUID())
        guard let reviewRevision = reviewRef.revision, let artifactRevision = artifactRef.revision else {
            throw ReviewError.persistence
        }
        let provenance = [
            "runID": run.id.uuidString, "reviewID": reviewRef.object.uuidString,
            "artifactID": artifactRef.object.uuidString, "model": ticket.modelName,
            "method": model == nil ? "source-comparison.v1" : "local-model+source-comparison.v1",
            "scope": "selectedTextOnly", "verification": "source", "facts": "unverified",
            "externalCalls": "0", "bytes": String(bytes)
        ]
        let (text, fragments, index) = report.render()
        let review = Content(
            title: localized("原文核对记录", "Source review"),
            text: text, links: ticket.inputs, fields: provenance,
            payload: try JSONEncoder().encode(report.observations)
        )
        let artifact = Content(title: report.title, text: text, fragments: fragments, links: ticket.inputs,
                               fields: provenance, payload: try JSONEncoder().encode(index))
        var finished = try transitioning(run, to: .completed, fields: provenance)
        finished.fields["action"] = "published"
        finished.links += [reviewRef, artifactRef]
        let results: [Record]
        do {
            results = try await library.commit([
                .insert(id: reviewRef.object, revision: reviewRevision, kind: "review", content: review),
                .insert(id: artifactRef.object, revision: artifactRevision, kind: "artifact", content: artifact),
                .revise(base: run.ref, content: finished)
            ], author: "agent.local", reason: "review.completed", validating: ticket.inputs,
               beforeCommit: { try permit.check(seal: true) })
        } catch LibraryError.unavailable { throw ReviewError.inaccessible }
        guard results.count == 3 else { throw ReviewError.persistence }
        return ReviewOutcome(run: results[2], review: results[0], artifact: results[1])
    }

    private func stop(_ id: UUID, issue: ReviewError) async throws {
        let ref = Reference(library: library.id, object: id)
        let run = try await library.read(ref)
        guard let state = RunState(rawValue: run.content.fields["state"] ?? ""),
              state == .awaitingApproval || state == .running else { return }
        let target: RunState = [.revoked, .expired].contains(issue) ? .cancelled : .failed
        do {
            _ = try await update(run, to: target, fields: [
                "read": "expired", "draft": "expired", "error": issue.rawValue
            ])
        } catch LibraryError.conflict {
            // Two competing cancellation paths can observe the same non-terminal revision.
            let latest = try await library.read(ref)
            guard latest.content.fields["state"] == target.rawValue else { throw ReviewError.persistence }
        }
    }

    private func transitioning(_ run: Record, to state: RunState, fields: [String: String]) throws -> Content {
        guard let old = RunState(rawValue: run.content.fields["state"] ?? ""), old.permits(state) else {
            throw ReviewError.alreadyFinished
        }
        var content = run.content
        content.fields.merge(fields) { _, new in new }
        content.fields["state"] = state.rawValue
        return content
    }

    private func update(_ run: Record, to state: RunState, fields: [String: String],
                        validating: [Reference] = [], permit: ReviewPermit? = nil) async throws -> Record {
        let content = try transitioning(run, to: state, fields: fields)
        let records: [Record]
        do {
            records = try await library.commit(
                [.revise(base: run.ref, content: content)],
                reason: "review." + state.rawValue, validating: validating,
                beforeCommit: { try permit?.check() })
        } catch LibraryError.unavailable { throw ReviewError.inaccessible }
        guard let record = records.first else { throw ReviewError.persistence }
        return record
    }

    private func localized(_ zh: String, _ en: String) -> String {
        Locale.preferredLanguages.first?.hasPrefix("zh") == true ? zh : en
    }
}
