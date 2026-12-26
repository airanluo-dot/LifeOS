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

    func ancestors(of id: UUID, limit: Int = .max) -> [AtlasItem] {
        var result = [AtlasItem](), parent = item(id)?.parent
        while result.count < limit, let next = item(parent) {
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
        let continuationY: CGFloat?
        /// A shared turn height keeps stems connected and clears adjacent staggered cards.
        static let forkRise: CGFloat = 48
        var width: CGFloat { item == nil ? 192 : 162 }
        var height: CGFloat { item == nil ? 54 : (item?.kind == "folder" ? 46 : 42) }
        var rect: CGRect { CGRect(x: center.x - width * 0.5, y: center.y - height * 0.5, width: width, height: height) }
    }

    /// All leaves on one side stem share an actual parent and a local x.
    /// The exact endpoints survive even when intermediate leaves are subpixel.
    struct Column: Hashable, Sendable {
        let parent: Int
        let x: CGFloat
    }

    struct Stem: Sendable {
        let baseY: CGFloat
        let tipY: CGFloat
        let color: Int
    }

    struct Layout: Sendable {
        let stems: [Column: Stem]
        let nodes: [Node]
        let lookup: [UUID: Int]
        let bounds: CGRect
        let scope: UUID?
        // Spatial lanes are sorted by x. Neither camera movement nor gestures rebuild the hierarchy.
        let stripes: [Int: [Int]]
        let edgeStripes: [Int: [Int]]
        let longEdges: [Int]
        private static let stripe: CGFloat = 120

        /// A hierarchy of representatives is derived from the fixed world origin.
        /// Moving the camera cannot change which item represents an occupied cell.
        /// Levels store real node indices, never copies of records or raster tiles.
        private struct Overview: Sendable {
            struct Cell: Hashable {
                let x: Int
                let y: Int
            }
            struct Entry: Sendable {
                let center: CGPoint
                let index: Int
            }
            let spacing: CGFloat
            let entries: [Entry]

            static func build(_ nodes: [Node]) throws -> [Self] {
                guard nodes.count > 32 else { return [] }
                var levels = [Self]()
                var pitch: CGFloat = 192
                var indices = Array(nodes.indices)
                while indices.count > 32 {
                    var next = [Int]()
                    var cells = Set<Cell>()
                    var points = [Entry]()
                    for (i, index) in indices.enumerated() {
                        if i.isMultiple(of: 1024) { try Task.checkCancellation() }
                        let center = nodes[index].center
                        let bin = Cell(x: Int(floor(center.x / pitch)), y: Int(floor(center.y / pitch)))
                        guard cells.insert(bin).inserted else { continue }
                        next.append(index)
                        points.append(Entry(center: center, index: index))
                    }
                    points.sort { $0.center.y < $1.center.y }
                    levels.append(Self(spacing: pitch, entries: points))
                    indices = next
                    pitch *= 2
                }
                return levels
            }

            func visible(in rect: CGRect) -> [Int] {
                var low = 0, high = entries.count
                while low < high {
                    let mid = (low + high) / 2
                    if entries[mid].center.y < rect.minY { low = mid + 1 }
                    else { high = mid }
                }
                var result = [Int]()
                let left = rect.minX, right = rect.maxX, bottom = rect.maxY
                for item in entries[low...] {
                    if item.center.y > bottom { break }
                    if item.center.x >= left && item.center.x <= right { result.append(item.index) }
                }
                return result
            }
        }
        private let overviews: [Overview]

        fileprivate init(nodes: [Node], lookup: [UUID: Int], bounds: CGRect, scope: UUID?,
                         stems: [Column: Stem]) throws {
            self.stems = stems
            overviews = try Overview.build(nodes)
            var rows: [Int: [Int]] = [:], edges: [Int: [Int]] = [:]
            var longEdges = [Int]()
            for i in nodes.indices {
                let n = nodes[i]
                let line = Int(floor(n.center.y / Self.stripe))
                rows[line, default: []].append(i)
                if let parent = n.parent {
                    let top = Int(floor((n.continuationY ?? nodes[parent].center.y) / Self.stripe))
                    if top - line > 3 { longEdges.append(i) }
                    else { for j in line...top { edges[j, default: []].append(i) } }
                }
            }
            for key in rows.keys { rows[key]?.sort { nodes[$0].center.x < nodes[$1].center.x } }
            self.nodes = nodes
            self.lookup = lookup
            self.bounds = bounds
            self.scope = scope
            self.stripes = rows
            self.edgeStripes = edges
            self.longEdges = longEdges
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
                    let a = node.continuationY == nil ? nodes[parent].center.x : x
                    if min(a, x, node.center.x) <= region.maxX && max(a, x, node.center.x) >= region.minX {
                        result.append(index)
                    }
                }
            }
            for index in longEdges {
                let node = nodes[index]
                guard let x = node.spineX, let y = node.continuationY else { continue }
                if min(x, node.center.x) <= region.maxX, max(x, node.center.x) >= region.minX,
                   node.center.y <= region.maxY, y >= region.minY { result.append(index) }
            }
            return result
        }

        /// A long stem can cross an entire viewport with both ends outside it.
        /// Preserve those crossings and the selected path during density sampling.
        func overviewEdges(in viewport: CGRect, visible: [Int], active: Set<Int>) -> [Int] {
            if longEdges.isEmpty && active.count < 8 {
                var result = visible
                for index in active where viewport.insetBy(dx: -100, dy: -192).contains(nodes[index].center)
                    && !visible.contains(index) { result.append(index) }
                return result
            }
            var result = visible
            var seen = Set(visible)
            let bounds = viewport.insetBy(dx: -30, dy: -50)
            for index in active where !seen.contains(index) {
                let node = nodes[index]
                guard let start = node.parent.map({ nodes[$0].center }) else { continue }
                if node.center.y <= bounds.maxY && (node.continuationY ?? start.y) >= bounds.minY,
                   min(node.center.x, start.x, node.spineX ?? start.x) <= bounds.maxX,
                   max(node.center.x, start.x, node.spineX ?? start.x) >= bounds.minX {
                    result.append(index)
                    seen.insert(index)
                }
            }
            for index in longEdges where !seen.contains(index) {
                let node = nodes[index]
                guard let x = node.spineX, let bottom = node.continuationY else { continue }
                if x >= bounds.minX, x <= bounds.maxX, bottom >= bounds.minY, node.center.y <= bounds.maxY {
                    result.append(index)
                }
            }
            return result
        }

        func node(_ id: UUID) -> Node? { lookup[id].map { nodes[$0] } }

        /// In overview the visible shape is a point. Do not leave an invisible card
        /// or its disclosure control active around it. Pick the nearest drawn dot.
        static let pointScale: CGFloat = 0.24
        static let overviewScale: CGFloat = 0.03
        static let focusRadius: CGFloat = 6
        static func pointRadius(scale: CGFloat, selected: Bool) -> CGFloat {
            (selected ? focusRadius : min(2.8, max(1.4, scale * 68))) / scale
        }

        func hit(_ point: CGPoint, scale: CGFloat, selected: Set<UUID>) -> (item: AtlasItem, disclosure: Bool)? {
            guard point.x.isFinite, point.y.isFinite, scale.isFinite, scale > 0 else { return nil }
            let points = scale < Self.pointScale
            let radius = points ? 11 / scale : 2
            let r = CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2)
            var candidates = visible(in: r, scale: scale)
            if scale < Self.overviewScale {
                candidates.append(contentsOf: selected.compactMap { lookup[$0] })
            }
            var closest: AtlasItem?
            var nearest = CGFloat.infinity
            for index in candidates.reversed() {
                let node = nodes[index]
                guard let item = node.item else { continue }
                if points {
                    let distance = hypot(node.center.x - point.x, node.center.y - point.y)
                    let radius = Self.pointRadius(scale: scale, selected: selected.contains(item.id))
                    if distance <= radius, distance < nearest { closest = item; nearest = distance }
                } else if node.rect.contains(point) {
                    let toggle = item.kind == "folder" && node.descendants > 0 && node.parent != nil
                    return (item, toggle && point.x > node.rect.maxX - 40)
                }
            }
            return closest.map { ($0, false) }
        }

        func visible(in rect: CGRect, scale: CGFloat) -> [Int] {
            guard scale.isFinite, scale > 0 else { return [] }
            // Dot radii are specified in screen points. A center just outside the
            // document crop can still paint (and be hit) inside the window.
            let halo = scale < Self.pointScale ? Self.pointRadius(scale: scale, selected: true) : 0
            let r = rect.insetBy(dx: -max(102, halo), dy: -max(48, halo))
                .intersection(bounds.insetBy(dx: -120, dy: -120))
            guard !r.isNull else { return [] }
            // Use the selected dot's diameter as an upper bound for a representative
            // cell. The next level doubles resolution in both dimensions.
            if scale < Self.overviewScale,
               let level = overviews.last(where: { $0.spacing * scale <= 2 * Self.focusRadius }) {
                return level.visible(in: r)
            }
            var result: [Int] = []
            for line in Int(floor(r.minY / Self.stripe))...Int(floor(r.maxY / Self.stripe)) {
                guard let row = stripes[line] else { continue }
                var lower = 0, upper = row.count
                while lower < upper {
                    let mid = (lower + upper) / 2
                    if nodes[row[mid]].center.x < r.minX { lower = mid + 1 } else { upper = mid }
                }
                while lower < row.count {
                    let index = row[lower], x = nodes[index].center.x
                    if x > r.maxX { break }
                    result.append(index)
                    lower += 1
                }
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
            // Fan out small folders. Once the children themselves are wide subtrees,
            // pack whole branches in two dimensions even if the parent has few children.
            // Otherwise six children per folder form a strip growing as 6ⁿ.
            var childWidth: CGFloat = 0, childHeight: CGFloat = 0, tallest: CGFloat = 0, count = 0
            for child in kids {
                guard let measure = spans[child] else { throw LibraryError.corrupt }
                childWidth += measure.width
                childHeight += measure.height
                tallest = max(tallest, measure.height)
                count += measure.leaves
            }
            let n = CGFloat(kids.count)
            let wide = childWidth > max(1450, (tallest + row) * 3.1)
            if kids.count > 6 || (kids.count > 1 && wide) {
                let ratio = (childHeight + 88 * n) / (childWidth + 44 * n)
                let ideal = Int((sqrt(n * 1.6 * ratio)).rounded(.up))
                let cols = min(kids.count, max(kids.count == 2 ? 1 : 2, ideal))
                var widths = Array(repeating: CGFloat.zero, count: cols)
                var heights = Array(repeating: CGFloat.zero, count: cols)
                for (i, child) in kids.enumerated() {
                    guard let branch = spans[child] else { throw LibraryError.corrupt }
                    let col = i % cols
                    widths[col] = max(widths[col], branch.width + 44)
                    heights[col] += branch.height + 88
                }
                spans[id] = Measure(width: widths.reduce(0, +),
                    height: row + (heights.max() ?? 88) - 88 + 15, columns: cols, leaves: count)
            } else {
                spans[id] = Measure(width: childWidth + CGFloat(kids.count - 1) * gap,
                                    height: tallest + row + 31, columns: 0, leaves: count)
            }
        }

        var nodes = [Node](), lookup = [UUID: Int]()
        var stems = [Column: Stem]()
        var hull = CGRect(x: -105, y: -27, width: 210, height: 119)
        var stack: [(UUID?, Int?, CGFloat, CGFloat, Int, Int, CGFloat?, CGFloat?)] = [(scope, nil, 0, 0, 0, 0, nil, nil)]
        while !stack.isEmpty {
            if nodes.count.isMultiple(of: 512) { try Task.checkCancellation() }
            let (id, parent, x, y, depth, color, sideStem, continuation) = stack.removeLast()
            guard let size = spans[id] else { throw LibraryError.corrupt }
            let index = nodes.count
            let isFold = id != scope && id.map(collapsed.contains) == true
            let node = Node(item: item(id), parent: parent, center: CGPoint(x: x, y: y), depth: depth, color: color,
                            descendants: id.flatMap { descendants[$0] } ?? (id == nil ? items.count : 0),
                            folded: isFold, reach: sqrt(CGFloat(size.leaves)), spineX: sideStem, continuationY: continuation)
            if let id { lookup[id] = index }
            nodes.append(node)
            hull = hull.union(node.rect.insetBy(dx: -9, dy: -20))
            guard !isFold, let branch = children[id] else { continue }
            var cursor = x - size.width / 2
            var widths = Array(repeating: CGFloat.zero, count: size.columns)
            var columnX = widths
            var heights = widths
            var previous = [CGFloat?](repeating: nil, count: size.columns)
            if size.columns > 0 {
                for (k, child) in branch.enumerated() {
                    let col = k % size.columns
                    widths[col] = max(widths[col], (spans[child]?.width ?? breadth) + 44)
                }
                for col in widths.indices {
                    columnX[col] = cursor + widths[col] / 2
                    cursor += widths[col]
                }
            }
            let pushed = stack.count
            for (k, child) in branch.enumerated() {
                if k.isMultiple(of: 1024) { try Task.checkCancellation() }
                guard let measure = spans[child] else { throw LibraryError.corrupt }
                let cx: CGFloat, cy: CGFloat, stem: CGFloat?, from: CGFloat?
                if size.columns > 0 {
                    let col = k % size.columns
                    let base = columnX[col]
                    let sign: CGFloat = base < x ? -1 : 1
                    cx = base + sign * 16
                    let firstY = y - row - (col.isMultiple(of: 2) ? 0 : 15)
                    let spine = base - sign * (widths[col] / 2 - 15)
                    cy = firstY - heights[col]
                    stem = spine
                    if k + size.columns >= branch.count {
                        let key = Column(parent: index, x: spine)
                        stems[key] = Stem(baseY: firstY + Node.forkRise, tipY: cy + Node.forkRise,
                                          color: depth == 0 ? col % 6 : color)
                    }
                    from = previous[col]
                    previous[col] = cy + Node.forkRise
                    heights[col] += measure.height + 88
                } else {
                    cx = cursor + measure.width / 2
                    cursor += measure.width + gap
                    let distance = abs(cx - x) / max(1, size.width * 0.5)
                    let bias = branch.count == 1 ? 0 : 31 * (1 - distance)
                    cy = y - row - bias
                    stem = nil
                    from = nil
                }
                stack.append((child, index, cx, cy, depth + 1, depth == 0 ? k % 6 : color, stem, from))
            }
            stack[pushed...].reverse()
        }
        return try Layout(nodes: nodes, lookup: lookup, bounds: hull, scope: scope, stems: stems)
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

    /// Keep the document above a subpixel at the small end. At the large end
    /// require eight floating-point subdivisions per logical screen point.
    func range(in size: CGSize, for layout: WorldTree.Layout) -> ClosedRange<Double> {
        let bounds = layout.bounds
        let span = max(1, abs(bounds.minX), abs(bounds.maxX), abs(bounds.minY), abs(bounds.maxY))
        let base = Double(fitScale(in: size, for: layout))
        let floor = -log2(max(2, Double(max(bounds.width, bounds.height)) * base))
        let ceiling = log2(1 / (Double(span).ulp * 8 * base))
        return floor...max(0, ceiling)
    }

    func scale(in size: CGSize, for layout: WorldTree.Layout) -> CGFloat {
        let allowed = range(in: size, for: layout)
        let value = exponent.isFinite ? max(allowed.lowerBound, min(allowed.upperBound, exponent)) : 0
        return fitScale(in: size, for: layout) * CGFloat(exp2(value))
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
        guard factor.isFinite, factor > 0, point.x.isFinite, point.y.isFinite else { return }
        let anchor = document(point, in: size, on: layout)
        let bounds = range(in: size, for: layout)
        let before = min(bounds.upperBound, max(bounds.lowerBound, exponent))
        exponent = min(bounds.upperBound, max(bounds.lowerBound, before + log2(factor)))
        let unit = scale(in: size, for: layout)
        center = CGPoint(x: anchor.x - (point.x - size.width / 2) / unit,
                         y: anchor.y - (point.y - size.height / 2) / unit)
    }

    mutating func pan(by delta: CGSize, in size: CGSize, on layout: WorldTree.Layout) {
        let c = origin(in: layout), unit = scale(in: size, for: layout)
        let next = CGPoint(x: c.x - delta.width / unit, y: c.y - delta.height / unit)
        if next.x.isFinite, next.y.isFinite { center = next }
    }

    /// On a local fold the parent may move in both document coordinates. Preserve
    /// its screen position and absolute scale. An untouched fit continues to fit.
    mutating func retain(_ id: UUID, in size: CGSize, from previous: WorldTree.Layout, to next: WorldTree.Layout) {
        guard center != nil || exponent != 0, let old = previous.node(id), let new = next.node(id) else { return }
        let anchor = screen(old.center, in: size, on: previous)
        let anchored = old.rect.intersects(rect(in: size, on: previous))
        let base = fitScale(in: size, for: next)
        let allowed = range(in: size, for: next)
        let target = log2(scale(in: size, for: previous) / base)
        exponent = min(allowed.upperBound, max(allowed.lowerBound, target))
        let s = scale(in: size, for: next)
        center = anchored ? CGPoint(x: new.center.x - (anchor.x - size.width / 2) / s,
                                    y: new.center.y - (anchor.y - size.height / 2) / s) : new.center
    }

    mutating func reveal(_ node: WorldTree.Node, in size: CGSize, on layout: WorldTree.Layout) {
        center = node.center
        exponent = log2(1.15 / Double(fitScale(in: size, for: layout)))
    }

    mutating func fit() { self = TreeViewport() }
}
