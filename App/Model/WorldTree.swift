import Foundation
import LifeCore

/// Immutable projection of an owner snapshot. Folder links, not path spelling, determine the crown.
struct WorldTree: Sendable {
    let items: [AtlasItem]
    let order: [UUID: Int]
    let children: [UUID?: [UUID]]
    let descendants: [UUID: Int]

    init(_ items: [AtlasItem]) throws {
        var lookup = [UUID: Int]()
        var children = [UUID?: [UUID]]()
        for (i, item) in items.enumerated() {
            if i.isMultiple(of: 512) { try Task.checkCancellation() }
            guard item.ref.revision != nil, item.ref.fragment == nil,
                  item.ref.library == items.first?.ref.library, lookup.updateValue(i, forKey: item.id) == nil
            else { throw LibraryError.corrupt }
            children[item.parent, default: []].append(item.id)
        }
        var stack = children[nil] ?? []
        var walk: [UUID] = []
        while let id = stack.popLast() {
            walk.append(id)
            if let branch = children[id] {
                guard let index = lookup[id], items[index].kind == "folder" else { throw LibraryError.corrupt }
                stack.append(contentsOf: branch)
            }
        }
        // Each edge came from a single parent value. Unreachable entries are orphans or cycles.
        guard walk.count == items.count else { throw LibraryError.invalidLink }
        var totals = [UUID: Int]()
        for id in walk.reversed() {
            if let branch = children[id] {
                totals[id] = branch.reduce(0) { $0 + 1 + (totals[$1] ?? 0) }
            }
        }
        self.items = items
        self.order = lookup
        self.children = children
        self.descendants = totals
    }

    func item(_ id: UUID?) -> AtlasItem? {
        guard let id, let index = order[id] else { return nil }
        return items[index]
    }

    func ancestors(of id: UUID) -> [AtlasItem] {
        var result = [AtlasItem](), parent = item(id)?.parent
        while let next = item(parent) {
            result.append(next)
            parent = next.parent
        }
        return result.reversed()
    }

    /// Only stable identifiers leave the model; indices below belong to this one layout.
    struct Node: Sendable {
        let item: AtlasItem?
        let parent: Int?
        let center: CGPoint
        let depth: Int
        let color: Int
        let descendants: Int
        let folded: Bool
        let reach: CGFloat
        let spineX: CGFloat?
        var width: CGFloat { item == nil ? 192 : (item?.kind == "folder" ? 162 : 154) }
        var height: CGFloat { item == nil ? 54 : (item?.kind == "folder" ? 46 : 42) }
        var rect: CGRect { CGRect(x: center.x - width * 0.5, y: center.y - height * 0.5, width: width, height: height) }
    }

    struct Layout: Sendable {
        let nodes: [Node]
        let lookup: [UUID: Int]
        let bounds: CGRect
        let scope: UUID?
        // Spatial lanes are sorted by x. Neither camera movement nor gestures rebuild the hierarchy.
        let stripes: [Int: [Int]]
        let edgeStripes: [Int: [Int]]
        private static let stripe: CGFloat = 120

        fileprivate init(nodes: [Node], lookup: [UUID: Int], bounds: CGRect, scope: UUID?) {
            var rows: [Int: [Int]] = [:], edges: [Int: [Int]] = [:]
            for i in nodes.indices {
                let n = nodes[i]
                let line = Int(floor(n.center.y / Self.stripe))
                rows[line, default: []].append(i)
                if let parent = n.parent {
                    // Very tall stems are shared; index the tip and the initial junction, not each intervening row.
                    let top = Int(floor(nodes[parent].center.y / Self.stripe))
                    for j in line...min(line + 2, top) { edges[j, default: []].append(i) }
                }
            }
            for key in rows.keys { rows[key]?.sort { nodes[$0].center.x < nodes[$1].center.x } }
            self.nodes = nodes
            self.lookup = lookup
            self.bounds = bounds
            self.scope = scope
            self.stripes = rows
            self.edgeStripes = edges
        }

        func edges(through viewport: CGRect) -> [Int] {
            let region = viewport.insetBy(dx: -28, dy: -32).intersection(bounds)
            guard !region.isNull else { return [] }
            var result = [Int](), used = Set<Int>()
            let range = Int(floor(region.minY / Self.stripe))...Int(floor(region.maxY / Self.stripe))
            for line in range {
                for index in edgeStripes[line] ?? [] where used.insert(index).inserted {
                    let node = nodes[index]
                    guard let parent = node.parent else { continue }
                    let x = node.spineX ?? node.center.x
                    let a = node.spineX != nil && nodes[parent].center.y - node.center.y >= 180
                        ? x : nodes[parent].center.x
                    if min(a, x, node.center.x) <= region.maxX && max(a, x, node.center.x) >= region.minX {
                        result.append(index)
                    }
                }
            }
            return result
        }

        func node(_ id: UUID) -> Node? { lookup[id].map { nodes[$0] } }

        func visible(in rect: CGRect, scale: CGFloat) -> [Int] {
            let r = rect.insetBy(dx: -102, dy: -48).intersection(bounds.insetBy(dx: -120, dy: -120))
            guard !r.isNull, scale.isFinite, scale > 0 else { return [] }
            var result: [Int] = []
            var nextY = -CGFloat.infinity
            let sample = scale < 0.03 ? 3.5 / scale : 0
            for line in Int(floor(r.minY / Self.stripe))...Int(floor(r.maxY / Self.stripe)) {
                guard let row = stripes[line], CGFloat(line) * Self.stripe >= nextY else { continue }
                var lower = 0, upper = row.count
                while lower < upper {
                    let mid = (lower + upper) / 2
                    if nodes[row[mid]].center.x < r.minX { lower = mid + 1 } else { upper = mid }
                }
                var nextX = -CGFloat.infinity
                var added = false
                while lower < row.count {
                    let index = row[lower], x = nodes[index].center.x
                    if x > r.maxX { break }
                    if x >= nextX {
                        result.append(index)
                        nextX = x + sample
                        added = true
                    }
                    lower += 1
                }
                if added { nextY = CGFloat(line) * Self.stripe + sample }
            }
            return result
        }
    }

    private struct Measure {
        let width: CGFloat
        let height: CGFloat
        let columns: Int
        let leaves: Int
    }

    /// Tidy bottom-up tree with a distinct fork for every edge. Broad flat folders use
    /// parallel leafy stems rather than a single line tens of thousands of points wide.
    func layout(scope requested: UUID? = nil, collapsed: Set<UUID> = []) throws -> Layout {
        let scope = item(requested)?.kind == "folder" ? requested : nil
        var traversal: [UUID?] = []
        var pending: [UUID?] = [scope]
        while !pending.isEmpty {
            let id = pending.removeLast()
            if traversal.count.isMultiple(of: 512) { try Task.checkCancellation() }
            traversal.append(id)
            if let id, id != scope, collapsed.contains(id) { continue }
            if let branch = children[id] { pending.append(contentsOf: branch.map(Optional.some)) }
        }
        let row: CGFloat = 147, gap: CGFloat = 14, breadth: CGFloat = 176
        var spans: [UUID?: Measure] = [:]
        for id in traversal.reversed() {
            let kids = children[id] ?? []
            if kids.isEmpty || (id != scope && id.map(collapsed.contains) == true) {
                spans[id] = Measure(width: breadth, height: 0, columns: 0, leaves: 1)
                continue
            }
            let terminal = kids.count > 6 && kids.allSatisfy { spans[$0]?.height == 0 }
            if terminal {
                let cols = max(2, Int(ceil(sqrt(Double(kids.count) * 0.64))))
                let rows = (kids.count + cols - 1) / cols
                spans[id] = Measure(width: CGFloat(cols) * 216,
                    height: row + CGFloat(rows - 1) * 82, columns: cols, leaves: kids.count)
            } else {
                var width: CGFloat = 0, height: CGFloat = 0, leaves = 0
                for child in kids {
                    guard let m = spans[child] else { throw LibraryError.corrupt }
                    width += m.width
                    height = max(height, m.height)
                    leaves += m.leaves
                }
                spans[id] = Measure(width: width + CGFloat(kids.count - 1) * gap,
                                    height: height + row, columns: 0, leaves: leaves)
            }
        }

        var nodes = [Node](), lookup = [UUID: Int]()
        var hull = CGRect(x: -105, y: -27, width: 210, height: 119)
        var stack: [(UUID?, Int?, CGFloat, CGFloat, Int, Int, CGFloat?)] = [(scope, nil, 0, 0, 0, 0, nil)]
        while !stack.isEmpty {
            if nodes.count.isMultiple(of: 512) { try Task.checkCancellation() }
            let (id, parent, x, y, depth, color, sideStem) = stack.removeLast()
            guard let size = spans[id] else { throw LibraryError.corrupt }
            let index = nodes.count
            let isFold = id != scope && id.map(collapsed.contains) == true
            let node = Node(item: item(id), parent: parent, center: CGPoint(x: x, y: y), depth: depth, color: color,
                            descendants: id.flatMap { descendants[$0] } ?? (id == nil ? items.count : 0),
                            folded: isFold, reach: sqrt(CGFloat(size.leaves)), spineX: sideStem)
            if let id { lookup[id] = index }
            nodes.append(node)
            hull = hull.union(node.rect.insetBy(dx: -9, dy: -20))
            guard !isFold, let branch = children[id] else { continue }
            var cursor = x + size.width / 2
            for k in branch.indices.reversed() {
                guard let measure = spans[branch[k]] else { throw LibraryError.corrupt }
                let cx: CGFloat, cy: CGFloat, stem: CGFloat?
                if size.columns > 0 {
                    let col = k % size.columns, tier = k / size.columns
                    let base = x - size.width / 2 + 108 + CGFloat(col) * 216
                    let sign: CGFloat = base < x ? -1 : 1
                    cx = base + sign * 14
                    cy = y - row - CGFloat(tier) * 82 - (col.isMultiple(of: 2) ? 0 : 15)
                    stem = base - sign * 89
                } else {
                    cx = cursor - measure.width / 2
                    cursor -= measure.width + gap
                    let distance = abs(cx - x) / max(1, size.width * 0.5)
                    let bias = branch.count == 1 ? 0 : 31 * (1 - distance)
                    cy = y - row - bias
                    stem = nil
                }
                stack.append((branch[k], index, cx, cy, depth + 1, depth == 0 ? k % 6 : color, stem))
            }
        }
        return Layout(nodes: nodes, lookup: lookup, bounds: hull, scope: scope)
    }
}

/// Document points are transformed afresh on every draw. A zoom is multiplicative about
/// the precise gesture location; a resize changes the fit scale without mutating the document.
struct TreeViewport: Codable, Equatable, Sendable {
    var center: CGPoint?
    var exponent: Double = 0

    func fitScale(in size: CGSize, for layout: WorldTree.Layout) -> CGFloat {
        max(1e-12, min(1.35, (max(1, size.width - 52) / layout.bounds.width),
                             max(1, size.height - 58) / layout.bounds.height))
    }

    func scale(in size: CGSize, for layout: WorldTree.Layout) -> CGFloat {
        fitScale(in: size, for: layout) * CGFloat(exp2(exponent))
    }

    func origin(in layout: WorldTree.Layout) -> CGPoint {
        center ?? CGPoint(x: layout.bounds.midX, y: layout.bounds.midY)
    }

    func screen(_ point: CGPoint, in size: CGSize, on layout: WorldTree.Layout) -> CGPoint {
        let unit = scale(in: size, for: layout), c = origin(in: layout)
        return CGPoint(x: (point.x - c.x) * unit + size.width / 2, y: (point.y - c.y) * unit + size.height / 2)
    }

    func document(_ point: CGPoint, in size: CGSize, on layout: WorldTree.Layout) -> CGPoint {
        let unit = scale(in: size, for: layout), c = origin(in: layout)
        return CGPoint(x: (point.x - size.width / 2) / unit + c.x, y: (point.y - size.height / 2) / unit + c.y)
    }

    func rect(in size: CGSize, on layout: WorldTree.Layout) -> CGRect {
        let p = document(.zero, in: size, on: layout)
        let s = scale(in: size, for: layout)
        return CGRect(x: p.x, y: p.y, width: size.width / s, height: size.height / s)
    }

    mutating func magnify(by factor: Double, at point: CGPoint, in size: CGSize, on layout: WorldTree.Layout) {
        guard factor.isFinite, factor > 0 else { return }
        let anchor = document(point, in: size, on: layout)
        let span = max(1, abs(anchor.x), abs(anchor.y))
        // Numerical resolution of an actual screen pixel, not preset camera stops.
        let base = fitScale(in: size, for: layout)
        let upper = log2(1 / (Double(span).ulp * 8 * Double(base)))
        exponent = max(-log2(max(2, Double(max(size.width, size.height)))), min(upper, exponent + log2(factor)))
        let unit = scale(in: size, for: layout)
        center = CGPoint(x: anchor.x - (point.x - size.width / 2) / unit,
                         y: anchor.y - (point.y - size.height / 2) / unit)
    }

    mutating func pan(by delta: CGSize, in size: CGSize, on layout: WorldTree.Layout) {
        let c = origin(in: layout), unit = scale(in: size, for: layout)
        let next = CGPoint(x: c.x - delta.width / unit, y: c.y - delta.height / unit)
        if next.x.isFinite, next.y.isFinite { center = next }
    }

    mutating func reveal(_ node: WorldTree.Node, in size: CGSize, on layout: WorldTree.Layout) {
        center = node.center
        exponent = log2(1.15 / Double(fitScale(in: size, for: layout)))
    }

    mutating func fit() { self = TreeViewport() }
}
