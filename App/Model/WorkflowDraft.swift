import Foundation
import LifeAgent

/// Per-sheet document state. Graph identity never depends on names, array
/// positions or geometry. Only the final validated value crosses into the host.
struct WorkflowDraft {
    enum Selection: Hashable, Sendable {
        case node(UUID), edge(UUID), budget
    }

    struct History {
        let value: WorkflowDefinition
        let selection: Selection?
    }

    static let width: Double = 192
    static let height: Double = 94
    static let column: Double = 306
    static let row: Double = 142
    static let padding: Double = 32

    private(set) var value: WorkflowDefinition
    var selection: Selection? {
        didSet { if oldValue != selection { editing = nil } }
    }
    private var earlier: [History] = []
    private var later: [History] = []
    private var editing: String?

    init(_ value: WorkflowDefinition) {
        self.value = value
        self.value.nodes = value.nodes.map(Self.editorNode)
        selection = value.nodes.first.map { .node($0.id) }
    }

    /// Only a fixed tool step has an argument editor. Never carry an
    /// invisible, previously typed invocation into the saved definition.
    private static func editorNode(_ node: WorkflowNode) -> WorkflowNode {
        guard node.kind != .tool else { return node }
        var result = node
        result.tool = ""
        result.arguments = "{}"
        return result
    }

    var canUndo: Bool { !earlier.isEmpty }
    var canRedo: Bool { !later.isEmpty }
    var canAdd: Bool { value.nodes.count < 128 }
    var canConnect: Bool { value.edges.count < 512 }
    var selectedNode: WorkflowNode? {
        guard case let .node(id) = selection else { return nil }
        return node(id)
    }
    var selectedEdge: WorkflowEdge? {
        guard case let .edge(id) = selection else { return nil }
        return value.edges.first { $0.id == id }
    }

    func node(_ id: UUID) -> WorkflowNode? { value.nodes.first { $0.id == id } }

    func displayName(_ node: WorkflowNode) -> String {
        let same = value.nodes.filter { $0.name == node.name }
        guard same.count > 1, let position = same.firstIndex(where: { $0.id == node.id }) else { return node.name }
        return "\(node.name) · #\(position + 1)"
    }

    private func undoState() -> History { History(value: value, selection: selection) }

    mutating func undo() {
        guard let state = earlier.popLast() else { return }
        later.append(undoState())
        restore(state)
    }

    mutating func redo() {
        guard let state = later.popLast() else { return }
        earlier.append(undoState())
        restore(state)
    }

    private mutating func restore(_ state: History) {
        value = state.value
        selection = state.selection
        editing = nil
    }

    private mutating func change(_ field: String? = nil, _ apply: (inout WorkflowDefinition) -> Void) {
        let previous = undoState()
        apply(&value)
        guard previous.value != value else { return }
        if field == nil || field != editing {
            earlier.append(previous)
            if earlier.count > 50 { earlier.removeFirst() }
        }
        later.removeAll()
        editing = field
    }

    mutating func rename(_ name: String) { change("name") { $0.name = name } }

    mutating func update(_ budget: ControlBudget) { change { $0.budget = budget } }

    mutating func update(_ node: WorkflowNode) {
        guard let i = value.nodes.firstIndex(where: { $0.id == node.id }) else { return }
        let old = value.nodes[i]
        let node = Self.editorNode(node)
        let text = [\WorkflowNode.name, \.instruction, \.operand, \.arguments].first {
            old[keyPath: $0] != node[keyPath: $0]
        }
        change(text.map { "\(node.id).\($0)" }) { $0.nodes[i] = node }
    }

    mutating func update(_ edge: WorkflowEdge) {
        guard let i = value.edges.firstIndex(where: { $0.id == edge.id }),
              edge.from == value.edges[i].from, edge.to == value.edges[i].to else { return }
        change { $0.edges[i] = edge }
    }

    /// Incoming edge order controls mapped values. Preserve the physical
    /// positions of all connections to other destinations, including branches.
    mutating func moveInput(_ edge: WorkflowEdge, by offset: Int) {
        let same = value.edges.indices.filter { value.edges[$0].to == edge.to }
        guard offset == -1 || offset == 1, let index = same.firstIndex(where: { value.edges[$0].id == edge.id }),
              same.indices.contains(index + offset) else { return }
        change { $0.edges.swapAt(same[index], same[index + offset]) }
    }

    /// Place additions near their source when possible. An attached node has
    /// an explicit mapping, never a silent grant to the entire run selection.
    @discardableResult
    mutating func add(_ node: WorkflowNode, after sourceID: UUID? = nil,
                      child: Bool = false, mapping: DataMapping = .orderOnly) -> UUID? {
        guard canAdd, self.node(node.id) == nil else { return nil }
        let source = sourceID.flatMap { self.node($0) }
        guard sourceID == nil || (source != nil && canConnect), !child || source != nil,
              mapping != .findings || source?.kind == .agent else { return nil }
        var next = Self.editorNode(node)
        let point = firstSpace(after: source)
        next.x = point.x
        next.y = point.y
        if source != nil, next.inputIndices == nil { next.inputIndices = [] }
        if child { next.parentID = sourceID }
        if next.kind == .loop, source?.kind != .loop { next.loopStart = sourceID }
        change { draft in
            draft.nodes.append(next)
            if let sourceID {
                draft.edges.append(WorkflowEdge(from: sourceID, to: next.id, mapping: mapping))
            }
        }
        selection = .node(next.id)
        return next.id
    }

    func ancestors(of id: UUID) -> [WorkflowNode] {
        let upstream = Self.upstream(id, in: value)
        return value.nodes.filter { upstream.contains($0.id) }
    }

    private static func upstream(_ id: UUID, in graph: WorkflowDefinition) -> Set<UUID> {
        let parents = Dictionary(grouping: graph.edges, by: \.to)
        var pending = [id], seen: Set<UUID> = []
        while let next = pending.popLast() {
            for edge in parents[next] ?? [] where seen.insert(edge.from).inserted {
                pending.append(edge.from)
            }
        }
        return seen
    }

    /// Both drag-to-connect and keyboard menus use the same eligibility test.
    func destinations(from id: UUID) -> [WorkflowNode] {
        guard canConnect, node(id) != nil else { return [] }
        var excluded = Self.upstream(id, in: value)
        excluded.insert(id)
        excluded.formUnion(value.edges.filter { $0.from == id }.map(\.to))
        return value.nodes.filter { !excluded.contains($0.id) }
    }

    @discardableResult
    mutating func connect(from id: UUID, to target: UUID, route: EdgeRoute = .always,
                          mapping: DataMapping = .orderOnly) -> UUID? {
        guard let start = node(id), destinations(from: id).contains(where: { $0.id == target }),
              route == .always || start.kind == .condition,
              mapping != .findings || start.kind == .agent else { return nil }
        let edge = WorkflowEdge(from: id, to: target, route: route, mapping: mapping)
        change { $0.edges.append(edge) }
        selection = .edge(edge.id)
        return edge.id
    }

    /// Drop only links whose targets disappeared or are no longer upstream.
    /// A loop that lost its entry is left incomplete, blocking save until the
    /// author explicitly chooses another entry. Undo restores the entire edit.
    mutating func removeSelection() {
        guard let selection else { return }
        switch selection {
        case .budget: return
        case .edge, .node: break
        }
        change { graph in
            switch selection {
            case let .node(id):
                graph.nodes.removeAll { $0.id == id }
                graph.edges.removeAll { $0.from == id || $0.to == id }
            case let .edge(id):
                graph.edges.removeAll { $0.id == id }
            case .budget: break
            }
            for i in graph.nodes.indices {
                let node = graph.nodes[i]
                guard node.parentID != nil || node.loopStart != nil else { continue }
                let upstream = Self.upstream(node.id, in: graph)
                if let parent = node.parentID, !upstream.contains(parent) { graph.nodes[i].parentID = nil }
                if let entry = node.loopStart, !upstream.contains(entry) { graph.nodes[i].loopStart = nil }
            }
        }
        self.selection = nil
    }

    static func rect(_ node: WorkflowNode, offset: CGSize = .zero) -> CGRect {
        let x = max(0, min(100_000, node.x + offset.width))
        let y = max(0, min(100_000, node.y + offset.height))
        return CGRect(x: x, y: y, width: width, height: height)
    }

    func destination(at point: CGPoint, from source: UUID) -> WorkflowNode? {
        destinations(from: source).last { Self.rect($0).insetBy(dx: -10, dy: -5).contains(point) }
    }

    var size: CGSize {
        let x = value.nodes.map(\.x).max() ?? 0
        let y = value.nodes.map(\.y).max() ?? 0
        return CGSize(width: x + Self.width + Self.padding * 2, height: y + Self.height + Self.padding * 3)
    }

    mutating func move(_ id: UUID, by delta: CGSize) {
        guard var node = node(id), delta.width.isFinite, delta.height.isFinite else { return }
        let rect = Self.rect(node, offset: delta)
        node.x = rect.minX
        node.y = rect.minY
        update(node)
        selection = .node(id)
    }

    /// Stable left-to-right dependency columns. A repetition is represented
    /// by loopStart and deliberately does not enter this acyclic layering.
    mutating func arrange() {
        let edges = Dictionary(grouping: value.edges, by: \.to)
        var levels: [UUID: Int] = [:]
        while levels.count < value.nodes.count {
            let previous = levels.count
            for node in value.nodes where levels[node.id] == nil {
                let parents = edges[node.id] ?? []
                let columns = parents.compactMap { levels[$0.from] }
                if columns.count == parents.count { levels[node.id] = (columns.max() ?? -1) + 1 }
            }
            guard levels.count > previous else { return }
        }
        let sizes = Dictionary(grouping: levels.values, by: { $0 }).mapValues(\.count)
        let rows = sizes.values.max() ?? 0
        var used: [Int: Int] = [:]
        change { graph in
            for i in graph.nodes.indices {
                let column = levels[graph.nodes[i].id] ?? 0
                let offset = Double(rows - (sizes[column] ?? 0)) / 2.0
                graph.nodes[i].x = Self.padding + Double(column) * Self.column
                graph.nodes[i].y = Self.padding + (Double(used[column, default: 0]) + offset) * Self.row
                used[column, default: 0] += 1
            }
        }
    }

    private func firstSpace(after source: WorkflowNode?) -> CGPoint {
        let occupied = value.nodes.map { Self.rect($0).insetBy(dx: -20, dy: -14) }
        func free(_ point: CGPoint) -> Bool {
            let proposed = CGRect(origin: point, size: CGSize(width: Self.width, height: Self.height))
            return !occupied.contains { $0.intersects(proposed) }
        }
        if let source, source.x <= 100_000 - Self.column {
            for row in 0...value.nodes.count {
                let point = CGPoint(x: source.x + Self.column, y: source.y + Double(row) * Self.row)
                if point.y <= 100_000, free(point) { return point }
            }
        }
        for slot in 0...((value.nodes.count + 1) * 4) {
            let point = CGPoint(x: Self.padding + Double(slot % 3) * Self.column,
                                y: Self.padding + Double(slot / 3) * Self.row)
            if free(point) { return point }
        }
        return CGPoint(x: Self.padding, y: Self.padding)
    }
}
