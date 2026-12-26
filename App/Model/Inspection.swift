import Foundation
import LifeCore

struct InspectionRequest: Equatable, Sendable {
    let ref: Reference?
    let pane: InspectorPane
    let generation: Int

    func load(in store: Library) async throws -> Inspection {
        var result = Inspection()
        guard let ref else { return result }
        switch pane {
        case .source: break
        case .incoming, .outgoing:
            let page = try await store.relationPage(for: ref, direction: pane == .outgoing ? .outgoing : .incoming)
            result.relations = page.items
            result.moreRelations = page.next
            if pane == .incoming { result.backlinks = try await store.backlinks(ref) }
        case .versions:
            result.history = try await store.history(ref)
            if ref.fragment != nil { result.relocation = try await store.relocate(ref) }
        case .verification:
            let evidence = try await store.evidence(for: ref, budget: 1_000)
            result.evidence = evidence
            for item in evidence.roots + evidence.counterevidence {
                try Task.checkCancellation()
                let latest = try await store.latest(item)
                if latest.revision != item.revision { result.changed.append(item) }
            }
            result.impacted = try await store.impacted(by: ref)
            let record = try await store.read(ref)
            result.revisionImpact = try await RevisionImpact.load(for: record, in: store)
        }
        return result
    }


}

struct Inspection: Sendable {
    var relations: [Record] = []
    var moreRelations: RelationCursor?
    var backlinks: [Record] = []
    var history: [Record] = []
    var relocation: AnchorMatch?
    var evidence: EvidenceReport?
    var changed: [Reference] = []
    var impacted: [Reference] = []
    var revisionImpact: RevisionImpact?
}

enum MemoryAction: String, Identifiable {
    case exclude, include, quarantine, lock, unlock
    var id: Self { self }

    var title: String {
        switch self {
        case .exclude: tr("Exclude from Agent Memory")
        case .include: tr("Allow Future Review Requests")
        case .quarantine: tr("Quarantine")
        case .lock: tr("Lock Editing")
        case .unlock: tr("Unlock Editing")
        }
    }

    func apply(to record: Record) throws -> Change {
        var body = record.content
        switch self {
        case .exclude: body.fields["memory"] = "excluded"
        case .include:
            guard record.space != .restricted, body.fields["memory"] != "lockedOut" else {
                throw WorkspaceError.disallowed
            }
            body.fields["memory"] = nil
        case .quarantine: body.fields["memory"] = "quarantined"
        case .lock: body.fields["locked"] = "true"
        case .unlock: body.fields["locked"] = nil
        }
        return .revise(base: record.ref, content: body)
    }
}

extension AnchorMatch.Status {
    var title: String {
        switch self {
        case .exact: tr("Exact match")
        case .reliable: tr("Same words and location in the latest version. Check the meaning again.")
        case .changed: tr("The location changed. Check the candidate manually.")
        case .ambiguous: tr("Several possible matches. No location was changed.")
        case .missing: tr("No match. The saved citation still points to the earlier version.")
        }
    }
}
