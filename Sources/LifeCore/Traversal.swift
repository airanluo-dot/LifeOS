import Foundation

public struct GraphQuery: Sendable, Equatable {
    public enum Direction: Sendable { case outgoing, incoming, either }
    public let start: Reference
    public let target: Reference?
    public let direction: Direction
    public let kinds: Set<String>
    public let validAtMS: Int64?
    public let maxDepth: Int
    public let maxNodes: Int
    public let edgeBudget: Int

    public init(start: Reference, target: Reference? = nil, direction: Direction = .either,
                kinds: Set<String> = [], validAtMS: Int64? = nil, maxDepth: Int = 3,
                maxNodes: Int = 500, edgeBudget: Int = 2000) {
        self.start = start
        self.target = target
        self.direction = direction
        self.kinds = kinds
        self.validAtMS = validAtMS
        self.maxDepth = maxDepth
        self.maxNodes = maxNodes
        self.edgeBudget = edgeBudget
    }
}

public struct GraphHop: Sendable, Equatable, Codable {
    public let relation: Reference
    public let edge: Edge
    public let reversed: Bool
    public var from: Reference { reversed ? edge.to : edge.from }
    public var to: Reference { reversed ? edge.from : edge.to }
}

public struct GraphPage: Sendable, Equatable {
    public enum Status: Sendable { case exhausted, page, deadline, nodeLimit, edgeLimit, found }
    public let hops: [GraphHop]
    public let inspected: Int
    public let visited: Int
    public let depthBoundary: Int
    public let status: Status
    public let cursor: UUID?
    public let path: [GraphHop]?
}

struct Exploration: Sendable {
    let query: GraphQuery
    let access: Access
    let sequence: Int64
    let target: Reference?
    let created = ContinuousClock.now
    var visited: Set<Reference>
    var queue: [(Reference, Int)]
    var position = 0
    var side = 0
    var after = ""
    var scopeOffset = 0
    var inspected = 0
    var depthBoundary = 0
    var previous: [Reference: (Reference, GraphHop)] = [:]

    func path(to destination: Reference) -> [GraphHop] {
        var result = [GraphHop](), ref = destination
        while let (parent, hop) = previous[ref] {
            result.append(hop)
            ref = parent
        }
        return result.reversed()
    }
}

extension Library {
    /// Breadth first. A cursor is process-local, bound to a query and grant and never a capability.
    /// Snapshot drift invalidates the cursor instead of merging two different histories.
    public func explore(_ query: GraphQuery, as access: Access = .owner, cursor: UUID? = nil,
                        limit: Int = 50, milliseconds: Int = 200) throws -> GraphPage {
        try bounds(limit, 0)
        if case .selection = access, query.validAtMS != nil { throw LibraryError.unavailable }
        guard (1...60_000).contains(milliseconds), query.maxDepth > 0,
              (1...100_000).contains(query.maxNodes), query.edgeBudget > 0 else { throw LibraryError.invalidRange }
        let now = ContinuousClock.now, until = now.advanced(by: .milliseconds(milliseconds))
        explorations = explorations.filter { $0.value.created.duration(to: now) < .seconds(600) }
        return try db.transaction {
            let sequence = try db.scalar("SELECT max(seq) FROM revisions")?.int ?? 0
            var state: Exploration
            if let cursor {
                guard let stored = explorations[cursor], stored.query == query,
                      stored.access == access, stored.sequence == sequence else { throw LibraryError.staleCursor }
                state = stored
            } else {
                let start = try project(query.start, as: access).ref
                let target = try query.target.map { try project($0, as: access).ref }
                state = Exploration(query: query, access: access, sequence: sequence, target: target,
                                    visited: [start], queue: [(start, 0)])
            }
            var hops = [GraphHop](), path: [GraphHop]?
            var status = GraphPage.Status.exhausted
            if state.target == state.queue.first?.0 {
                status = .found
                path = []
            }
            var progressed = false
            while status == .exhausted, state.position < state.queue.count {
                try Task.checkCancellation()
                if hops.count >= limit { status = .page; break }
                if state.inspected >= query.edgeBudget { status = .edgeLimit; break }
                if state.visited.count >= query.maxNodes { status = .nodeLimit; break }
                if progressed && ContinuousClock.now >= until { status = .deadline; break }

                let (node, depth) = state.queue[state.position]
                let reverse = query.direction == .incoming || state.side == 1
                let batch: [Record]
                if case .selection(let grants) = access {
                    // Advance by grant, even when filtering nonedges. No global relation count or prefetch.
                    if state.scopeOffset < grants.count {
                        let ref = grants[state.scopeOffset]
                        state.scopeOffset += 1
                        progressed = true
                        guard let candidate = try authorizedRelation(ref, grants: grants),
                              let edge = candidate.content.edge,
                              (reverse ? edge.to : edge.from).object == node.object else { continue }
                        batch = [candidate]
                    } else { batch = [] }
                } else {
                    batch = try batchEdges(node, reverse: reverse, after: state.after)
                }
                if batch.isEmpty {
                    if state.side == 0 && query.direction == .either { state.side = 1 }
                    else { state.position += 1; state.side = 0 }
                    state.after = ""
                    state.scopeOffset = 0
                    progressed = true
                    continue
                }
                for (position, record) in batch.enumerated() {
                    if hops.count >= limit || state.visited.count >= query.maxNodes ||
                        state.inspected >= query.edgeBudget || (position > 0 && ContinuousClock.now >= until) { break }
                    progressed = true
                    state.after = record.id.uuidString
                    state.inspected += 1
                    guard let edge = record.content.edge,
                        query.kinds.isEmpty || query.kinds.contains(edge.kind) else { continue }
                    if let time = query.validAtMS,
                        (record.content.validFromMS ?? .min) > time || (record.content.validUntilMS ?? .max) <= time {
                        continue
                    }
                    let hop = GraphHop(relation: record.ref, edge: edge, reversed: reverse)
                    guard hop.from.object == node.object, hop.from.revision == node.revision,
                        node.fragment == nil || hop.from.fragment == node.fragment,
                        !state.visited.contains(hop.to) else { continue }
                    if case .selection = access {
                        guard (try? project(hop.to, as: access)) != nil else { continue }
                    }
                    state.visited.insert(hop.to)
                    state.previous[hop.to] = (node, hop)
                    hops.append(hop)
                    if hop.to == state.target {
                        path = state.path(to: hop.to)
                        status = .found
                        break
                    }
                    if depth + 1 < query.maxDepth { state.queue.append((hop.to, depth + 1)) }
                    else { state.depthBoundary += 1 }
                }
            }
            var next: UUID?
            if let cursor { explorations[cursor] = nil }
            if status == .page || status == .deadline {
                if explorations.count >= 16, let oldest = explorations.min(by: { $0.value.created < $1.value.created }) {
                    explorations[oldest.key] = nil
                }
                let key = UUID()
                explorations[key] = state
                next = key
            }
            return GraphPage(hops: hops, inspected: state.inspected, visited: state.visited.count,
                             depthBoundary: state.depthBoundary, status: status, cursor: next, path: path)
        }
    }

    public func cancelExploration(_ cursor: UUID) { explorations[cursor] = nil }

    private func batchEdges(_ node: Reference, reverse: Bool, after: String) throws -> [Record] {
        let column = reverse ? "dst" : "src"
        return try db.run("""
            SELECT r.snapshot,r.checksum FROM edges e JOIN heads h ON h.object=e.object JOIN revisions r ON r.rev=h.rev
            WHERE e.\(column)=? AND e.object>? ORDER BY e.object LIMIT 32
            """, [.id(node.object), .text(after)]).map(Self.decode)
    }
}
