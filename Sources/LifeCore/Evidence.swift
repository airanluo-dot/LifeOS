import Foundation

public struct EvidenceReport: Sendable, Equatable {
    public let roots: [Reference]
    public let repeatedRoots: [Reference]
    public let cycles: [[Reference]]
    public let gaps: [Reference]
    public let counterevidence: [Reference]
    public let truncated: Bool
}

public struct AnchorMatch: Sendable, Equatable {
    public enum Status: Sendable { case exact, reliable, ambiguous, changed, missing }
    public let source: Reference
    public let status: Status
    public let candidates: [Reference]
    public let reason: String
}

extension Library {
    static let dependencyKinds: Set<String> = ["cites", "supports", "refutes", "dependsOn", "derivedFrom",
                                               "uses", "evidence", "contradicts", "supersedes"]
    static let outputKinds: Set<String> = ["claim", "memory", "artifact", "review", "plan", "run", "summary",
                                          "decision", "task", "translation", "transcript", "ocr"]

    public func backlinks(_ ref: Reference) throws -> [Record] {
        try db.transaction {
            _ = try fetch(ref)
            return try linked(ref, matchVersion: true)
        }
    }

    func linked(_ ref: Reference, matchVersion: Bool) throws -> [Record] {
        let rows = try db.run("""
            SELECT r.snapshot,r.checksum FROM heads h JOIN revisions r ON r.rev=h.rev
            WHERE h.object IN (SELECT source FROM dependencies WHERE target=?) ORDER BY h.seq DESC
            """, [.id(ref.object)])
        return try rows.map(Self.decode).filter { record in
            record.content.links.contains {
                $0.object == ref.object && (ref.fragment == nil || $0.fragment == ref.fragment)
                    && (!matchVersion || ref.revision == nil || $0.revision == ref.revision)
            }
        }
    }

    /// Only trace source dependencies. A topic, a selection or a bookmark is not a factual inference.
    public func impacted(by ref: Reference) throws -> [Reference] {
        try db.transaction {
            _ = try fetch(ref)
            var pending = [ref], seen: Set<UUID> = [ref.object], index = 0
            while index < pending.count {
                let target = pending[index]
                index += 1
                var sources = try linked(target, matchVersion: false).filter { Self.outputKinds.contains($0.kind) }.map(\.ref)
                for record in try adjacent(target, as: .owner, exactVersion: false) {
                    guard let edge = record.content.edge, Self.dependencyKinds.contains(edge.kind),
                        edge.to.object == target.object, target.fragment == nil || edge.to.fragment == target.fragment
                    else { continue }
                    sources.append(try fetch(edge.from.latest).ref)
                }
                for source in sources where seen.insert(source.object).inserted { pending.append(source) }
            }
            return Array(pending.dropFirst())
        }
    }

    /// Freeze a graph analysis in a single read transaction. Missing grants never contribute hidden counts.
    public func evidence(for ref: Reference, as access: Access = .owner, budget: Int = 10_000) throws -> EvidenceReport {
        guard budget > 0 else { throw LibraryError.invalidRange }
        return try db.transaction {
            let start = try project(ref, as: access).ref
            var stack: [(Reference, Bool)] = [(start, false)]
            var active: [Reference] = [], activeIndex: [Reference: Int] = [:], expanded = Set<Reference>()
            var roots = [Reference](), rootIDs = Set<UUID>(), repeats = [Reference](), gaps = [Reference]()
            var cycles = [[Reference]](), counter = [Reference](), remaining = budget
            while let (node, leaving) = stack.last, remaining > 0 {
                stack.removeLast()
                if leaving {
                    activeIndex[node] = nil
                    active.removeLast()
                    continue
                }
                remaining -= 1
                if let first = activeIndex[node] {
                    cycles.append(Array(active[first...]) + [node])
                    continue
                }
                let record = try fetch(node)
                let derived = Self.outputKinds.contains(record.kind)
                if derived, !expanded.insert(node).inserted { continue }
                var next = [Reference]()
                for relation in try adjacent(node, as: access) {
                    guard let edge = relation.content.edge, edge.from == node, Self.dependencyKinds.contains(edge.kind)
                    else { continue }
                    if ["refutes", "contradicts"].contains(edge.kind) {
                        counter.append(edge.to)
                    } else { next.append(edge.to) }
                }
                if derived && node.fragment == nil {
                    for link in record.content.links where (try? project(link, as: access)) != nil {
                        next.append(link)
                    }
                }
                if next.isEmpty {
                    if derived { gaps.append(node) }
                    else if rootIDs.insert(node.object).inserted { roots.append(node) }
                    else if !repeats.contains(where: { $0.object == node.object }) { repeats.append(node) }
                    continue
                }
                activeIndex[node] = active.count
                active.append(node)
                stack.append((node, true))
                for link in next.reversed() { stack.append((link, false)) }
            }
            return EvidenceReport(roots: roots, repeatedRoots: repeats, cycles: cycles, gaps: gaps,
                                  counterevidence: counter, truncated: stack.contains { !$0.1 })
        }
    }

    /// Candidates are advisory. Even a unique mapping is never written back to a citation.
    public func relocate(_ ref: Reference) throws -> AnchorMatch {
        try db.transaction {
            let source = try fetch(ref), latest = try fetch(ref.latest)
            guard let old = source.content.fragments.first(where: { $0.id == ref.fragment }) else {
                throw LibraryError.invalidAnchor
            }
            if source.revision == latest.revision {
                return AnchorMatch(source: ref, status: .exact, candidates: [ref], reason: "same-revision")
            }
            let sameQuote = latest.content.fragments.filter { $0.quote.utf8.elementsEqual(old.quote.utf8) }
            let best = sameQuote.filter { candidate in
                switch (old.anchor, candidate.anchor) {
                case let (.text(block, _, _, prefix, suffix), .text(other, _, _, before, after)):
                    return block == other && prefix == before && suffix == after
                        && (!before.isEmpty || !after.isEmpty || candidate.id == old.id)
                default:
                    return source.content.original == latest.content.original && old.anchor == candidate.anchor
                }
            }
            if best.count == 1 {
                return AnchorMatch(source: ref, status: .reliable, candidates: [latest.ref(best[0].id)],
                                   reason: "unique-quote-and-anchor")
            }
            // A corrected quote at the old time wins over a still-identical sentence elsewhere.
            // The result remains advisory, including when an editor reused the fragment ID.
            let stable = latest.content.fragments.filter { candidate in
                if candidate.id == old.id { return true }
                switch old.anchor {
                case .text: return false
                default: return old.anchor == candidate.anchor && source.content.original == latest.content.original
                }
            }
            let matches = !best.isEmpty ? best : (stable.isEmpty ? sameQuote : stable)
            return AnchorMatch(source: ref,
                               status: matches.isEmpty ? .missing : (matches.count > 1 ? .ambiguous : .changed),
                               candidates: matches.map { latest.ref($0.id) }, reason: "manual-review-required")
        }
    }
}
