import Foundation
import LifeCore

/// Owner-facing preview. It carries references only and never serves as a model grant.
/// Rechecking one finding does not hand the model the full historical report.
public struct FindingRecheck: Sendable {
    public struct Source: Sendable, Equatable {
        public let saved: Reference
        public let status: AnchorMatch.Status
        public let candidates: [Reference]
    }

    public let finding: Reference
    public let sources: [Source]

    public var historicalInputs: [Reference] { sources.map(\.saved) + [finding] }

    public static func preview(_ finding: Reference, in library: Library) async throws -> Self {
        guard finding.fragment != nil, finding.revision != nil else { throw ReviewError.invalidScope }
        guard case .exact = await library.resolve(finding, as: .selection([finding])) else {
            throw ReviewError.inaccessible
        }
        let artifact = try await library.read(finding)
        let saved = try FindingIndex.sources(for: finding, in: artifact)
        var sources = [Source]()
        for ref in saved {
            try Task.checkCancellation()
            let status: AnchorMatch.Status
            let candidates: [Reference]
            if ref.fragment == nil {
                let current = try await library.latest(ref).ref
                status = current == ref ? .exact : .changed
                candidates = [current]
            } else {
                let match = try await library.relocate(ref)
                status = match.status
                candidates = match.candidates
            }
            for candidate in candidates {
                guard case .exact = await library.resolve(candidate, as: .selection([candidate])) else {
                    throw ReviewError.inaccessible
                }
            }
            sources.append(Source(saved: ref, status: status, candidates: candidates))
        }
        return Self(finding: finding, sources: sources)
    }

    /// For changed or ambiguous anchors the owner must supply an exact candidate. Even a
    /// reliable match is only a proposal. A fresh ReviewTicket must be previewed and approved.
    public func proposedInputs(confirming decisions: [Reference: Reference]) throws -> [Reference] {
        guard Set(decisions.keys).isSubset(of: Set(sources.map(\.saved))) else { throw ReviewError.invalidScope }
        var selected: [Reference] = []
        for source in sources {
            guard !source.candidates.isEmpty else { throw ReviewError.inaccessible }
            if let choice = decisions[source.saved] {
                guard source.candidates.contains(choice) else { throw ReviewError.invalidScope }
                selected.append(choice)
            } else if [.exact, .reliable].contains(source.status), source.candidates.count == 1 {
                selected.append(source.candidates[0])
            } else {
                throw ReviewError.approvalRequired
            }
        }
        selected.append(finding)
        guard Set(selected).count == selected.count else { throw ReviewError.invalidScope }
        return selected
    }
}
