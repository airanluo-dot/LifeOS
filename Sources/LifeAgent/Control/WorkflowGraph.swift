import Foundation
import LifeCore

/// One entry and one exit per bounded loop. The only back edge is the
/// loopStart field of a loop node. Other edges must form a DAG.
struct WorkflowGraph: Sendable {
    let order: [WorkflowNode]
    let incoming: [UUID: [WorkflowEdge]]
    let bodies: [UUID: Set<UUID>]

    init(_ workflow: WorkflowDefinition) throws {
        guard workflow.version == 1 else { throw ControlFailure.unsupportedVersion }
        try workflow.budget.validate()
        let nodes = workflow.nodes
        let edges = workflow.edges
        guard validTitle(workflow.name), (1...128).contains(nodes.count),
              workflow.agentIDs.count <= 32, edges.count <= 512,
              Set(nodes.map(\.id)).count == nodes.count, Set(edges.map(\.id)).count == edges.count
        else { throw ControlFailure.invalidGraph }
        let byID = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0) })
        var incoming = [UUID: [WorkflowEdge]]()
        var outgoing = [UUID: [WorkflowEdge]]()
        for node in nodes { try node.validate() }
        for edge in edges {
            guard edge.from != edge.to, let source = byID[edge.from], let target = byID[edge.to],
                  source.kind == .condition || edge.route == .always,
                  edge.mapping != .findings || source.kind == .agent,
                  !incoming[edge.to, default: []].contains(where: { $0.from == edge.from })
            else { throw ControlFailure.invalidGraph }
            guard edge.mapping.canDeliver(to: target.kind) else { throw ControlFailure.invalidMapping }
            incoming[edge.to, default: []].append(edge)
            outgoing[edge.from, default: []].append(edge)
        }
        var prior = [UUID: Set<UUID>](), order = [WorkflowNode]()
        while order.count < nodes.count {
            let count = order.count
            for node in nodes where prior[node.id] == nil {
                let parents = incoming[node.id, default: []].map(\.from)
                guard parents.allSatisfy({ prior[$0] != nil }) else { continue }
                var ancestors = Set(parents)
                for parent in parents { ancestors.formUnion(prior[parent, default: []]) }
                if let parent = node.parentID, !ancestors.contains(parent) { throw ControlFailure.invalidGraph }
                prior[node.id] = ancestors
                order.append(node)
            }
            guard order.count > count else { throw ControlFailure.invalidGraph }
        }
        var occupied = Set<UUID>(), bodies = [UUID: Set<UUID>]()
        var limit = nodes.count
        for node in nodes where node.kind == .loop {
            guard let start = node.loopStart, prior[node.id, default: []].contains(start)
            else { throw ControlFailure.invalidLoop }
            let inside = prior[node.id, default: []].filter { $0 == start || prior[$0, default: []].contains(start) }
            let body = inside.union([node.id])
            guard occupied.isDisjoint(with: body),
                  inside.allSatisfy({ id in
                      byID[id]?.kind != .loop && outgoing[id, default: []].allSatisfy { body.contains($0.to) }
                  }), body.subtracting([start]).allSatisfy({ id in
                      incoming[id, default: []].allSatisfy { body.contains($0.from) }
                  })
            else { throw ControlFailure.invalidLoop }
            occupied.formUnion(body)
            limit += body.count * (node.iterations - 1)
            guard limit <= 512 else { throw ControlFailure.invalidLoop }
            bodies[node.id] = body
        }
        self.order = order
        self.incoming = incoming
        self.bodies = bodies
    }
}

extension WorkflowRun {
    func isActive(_ edge: WorkflowEdge) -> Bool {
        guard let parent = step(edge.from), parent.state == .completed else { return false }
        switch edge.route {
        case .always: return true
        case .whenTrue: return parent.branch == true
        case .whenFalse: return parent.branch == false
        }
    }

    func acceptsInputs(for node: WorkflowNode, edges: [WorkflowEdge]) -> Bool {
        guard !edges.isEmpty else { return true }
        return node.requireAllInputs == true ? edges.allSatisfy(isActive) : edges.contains(where: isActive)
    }

    func respectsRoutes(in definition: WorkflowDefinition) -> Bool {
        let incoming = Dictionary(grouping: definition.edges, by: \.to)
        for node in definition.nodes {
            guard let current = step(node.id) else { return false }
            guard current.state.finished else { continue }
            let edges = incoming[node.id] ?? []
            guard edges.allSatisfy({ step($0.from)?.state.finished == true }),
                  acceptsInputs(for: node, edges: edges) == (current.state == .completed) else { return false }
        }
        return true
    }
}

extension WorkflowNode {
    func matches(_ values: [String]) throws -> Bool {
        switch test {
        case .always: return true
        case .nonempty: return values.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        case .contains: return values.contains { $0.localizedStandardContains(operand) }
        case .equals: return values.contains(operand)
        case .countAtLeast:
            guard let expected = Int(operand) else { throw ControlFailure.invalidMapping }
            return values.count >= expected
        }
    }

    func mapValues(_ values: [String]) throws -> String {
        switch transform {
        case .join: return values.joined(separator: "\n")
        case .firstLine: return values.lazy.compactMap { $0.split(whereSeparator: \.isNewline).first }.first.map(String.init) ?? ""
        case .count: return String(values.count)
        case .uniqueLines:
            return values.flatMap { $0.split(whereSeparator: \.isNewline) }.controlUnique().joined(separator: "\n")
        case .jsonField:
            return try values.map { text in
                guard let fields = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                      let value = fields[operand], !(value is NSNull) else { throw ControlFailure.invalidMapping }
                if let string = value as? String { return string }
                let json = try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys])
                return String(decoding: json, as: UTF8.self)
            }.joined(separator: "\n")
        }
    }
}
