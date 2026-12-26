import Foundation
import LifeAgent
import LifeCore

/// An owner-side preview of a single finding. The displayed candidates are checked again at handoff.
struct FindingReview: Sendable {
    let plan: FindingRecheck
    let excerpts: [Reference: Excerpt]
    let locations: [Reference: String]
    private let library: Library

    static func load(_ finding: Reference, from library: Library) async throws -> Self {
        let plan = try await FindingRecheck.preview(finding, in: library)
        var excerpts: [Reference: Excerpt] = [:]
        var locations: [Reference: String] = [:]
        for source in plan.sources {
            for ref in [source.saved] + source.candidates where excerpts[ref] == nil {
                try Task.checkCancellation()
                let record = try await library.read(ref)
                let excerpt = try await library.excerpt(ref, as: .selection([ref]))
                excerpts[ref] = excerpt
                locations[ref] = [record.content.title, record.fragment(ref)?.location]
                    .compactMap { $0 }.joined(separator: " · ")
            }
        }
        return Self(plan: plan, excerpts: excerpts, locations: locations, library: library)
    }

    func currentInputs(decisions: [Reference: Reference]) async throws -> [Reference] {
        guard plan.sources.allSatisfy({ $0.status == .exact || decisions[$0.saved] != nil }) else {
            throw ReviewError.approvalRequired
        }
        let refreshed = try await FindingRecheck.preview(plan.finding, in: library)
        guard refreshed.sources == plan.sources else { throw WorkspaceError.stale }
        return try refreshed.proposedInputs(confirming: decisions)
    }
}

struct RevisionImpact: Sendable {
    let dependents: [Reference]
    let findings: [Reference]
    let difference: RevisionDifference

    static func load(for source: Record, in library: Library) async throws -> Self? {
        guard let previous = source.previous else { return nil }
        let prior = Reference(library: source.library, object: source.id, revision: previous)
        let diff = try await library.compare(prior, source.ref)
        let dependent = try await library.affectedByRevision(source.ref)
        var findings: [Reference] = []
        for ref in dependent {
            try Task.checkCancellation()
            let item = try await library.read(ref)
            if item.kind == "artifact", let affected = try? FindingIndex.affected(in: item, by: diff) {
                findings.append(contentsOf: affected)
            }
        }
        return Self(dependents: dependent, findings: findings, difference: diff)
    }
}
