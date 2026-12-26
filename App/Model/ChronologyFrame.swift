import Foundation
import LifeCore

struct ChronologyNode: Identifiable, Sendable, Equatable {
    let item: AtlasItem
    let rect: CGRect
    let anchor: CGPoint
    let attach: CGPoint
    let junction: CGPoint
    let side: Int
    let lane: Int
    let usesRecordedFallback: Bool
    let timestamp: Int64
    let index: Int
    var id: UUID { item.id }
}

struct ChronologyBranch: Sendable, Equatable {
    let id: UUID
    let side: Int
    let depth: Int
    let start: CGPoint
    let control1: CGPoint
    let control2: CGPoint
    let end: CGPoint
}

/// A range of off-screen leaves, indexed in one side's alternating stream. A range can
/// describe millions of items without copying titles, references or per-item frames.
struct ChronologyFold: Equatable, Sendable {
    let indices: Range<Int>
    let parity: Int
    let onLeft: Bool
    var count: Int { indices.count }
    func index(_ offset: Int) -> Int { (indices.lowerBound + offset) * 2 + parity }
}

struct ChronologyFoldMark: Equatable, Sendable {
    let y: CGFloat
    let side: Int
}

struct ChronologyFrame: Sendable {
    fileprivate let geometry: ChronologyGeometry
    let totalCount: Int
    fileprivate(set) var nodes = [ChronologyNode]()
    fileprivate(set) var branches = [ChronologyBranch]()
    fileprivate(set) var folds = [ChronologyFold]()
    fileprivate(set) var hiddenLeft = 0
    fileprivate(set) var hiddenRight = 0
    fileprivate(set) var hiddenAbove = 0
    fileprivate(set) var hiddenBelow = 0
    var visibleCandidates: Int { totalCount - hiddenAbove - hiddenBelow }
    var isTruncated: Bool { nodes.count < totalCount }
    var axisX: CGFloat { CGFloat(geometry.axisX) }
    var unit: Double { geometry.unit }
    var maximumZoom: Double { geometry.maximumZoom }

    func y(for time: Int64) -> CGFloat { CGFloat(geometry.y(time)) }
    func time(atY y: CGFloat) -> Int64 { geometry.time(Double(y)) }
    func node(at point: CGPoint) -> ChronologyNode? { nodes.first { $0.rect.contains(point) } }

    /// As a card leaves the horizontal window it folds into a route marker. Keep
    /// vertical scrolling conventional, including partially visible top/bottom rows.
    func opacity(of node: ChronologyNode) -> Double {
        if geometry.width < geometry.cardWidth + 16 { return 1 }
        let margin = min(node.rect.minX, geometry.width - node.rect.maxX)
        let fade = max(0, min(1, (margin + 12) / 18))
        return fade * fade * (3 - 2 * fade)
    }

    fileprivate mutating func conceal(_ range: Range<Int>, parity: Int, onLeft: Bool) {
        guard !range.isEmpty else { return }
        if onLeft { hiddenLeft += range.count }
        else { hiddenRight += range.count }
        if let prior = folds.last, prior.parity == parity, prior.onLeft == onLeft,
           prior.indices.upperBound == range.lowerBound {
            folds[folds.count - 1] = ChronologyFold(indices: prior.indices.lowerBound..<range.upperBound,
                                                   parity: parity, onLeft: onLeft)
        } else {
            folds.append(ChronologyFold(indices: range, parity: parity, onLeft: onLeft))
        }
    }

    /// Draw a visible mark even when every card at that instant has folded. Skip
    /// indistinguishable projections by binary search, preserving the exact ranges above.
    func foldMarks(on axis: Chronology) -> [ChronologyFoldMark] {
        var marks: [ChronologyFoldMark] = []
        var last = [Double.nan, Double.nan]
        for fold in folds {
            let side = fold.parity == 0 ? -1 : 1
            var k = 0
            while k < fold.count {
                let y = geometry.y(axis.times[fold.index(k)])
                let previous = last[fold.parity]
                if previous.isNaN || abs(previous - y) >= 6 {
                    last[fold.parity] = y
                    if y >= 0 && y <= geometry.height {
                        marks.append(ChronologyFoldMark(y: y, side: side))
                    }
                }
                let reference = last[fold.parity]
                var low = k + 1, high = fold.count
                while low < high {
                    let mid = (low + high) / 2
                    if abs(geometry.y(axis.times[fold.index(mid)]) - reference) < 6 { low = mid + 1 }
                    else { high = mid }
                }
                k = low
            }
        }
        return marks
    }

    /// Target the boundary of a folded branch. A far-away pan can return in one step.
    func step(onLeft: Bool, axis: Chronology) -> CGSize? {
        var best = Double.infinity
        for fold in folds where fold.onLeft == onLeft {
            for index in [fold.index(0), fold.index(fold.count - 1)] {
                let placement = axis.placement(at: index, geometry: geometry)
                let x = axisX + CGFloat(placement.side) * (placement.distance + geometry.cardWidth / 2)
                let distance = geometry.cardWidth / 2 + (onLeft ? -x : x - geometry.width)
                best = min(best, distance + 16)
            }
        }
        guard best.isFinite else { return nil }
        let advance = max(geometry.stride, best)
        return CGSize(width: onLeft ? advance : -advance, height: 0)
    }

    fileprivate mutating func add(_ node: ChronologyNode) {
        nodes.append(node)
        let sign = CGFloat(node.side)
        let reach = abs(node.junction.x - node.anchor.x)
        let split = abs(node.attach.x - node.junction.x)
        // Finish turning before the nearest card starts. Distant leaves in the same
        // bundle share a trunk along the outer edge of earlier labels.
        let turn = min(reach, CGFloat(geometry.gap) * 0.86)
        let elbow = turn == reach ? node.junction : CGPoint(
            x: node.anchor.x + sign * turn, y: node.junction.y
        )
        branches.append(ChronologyBranch(
            id: node.id, side: node.side, depth: 0, start: node.anchor,
            control1: CGPoint(x: node.anchor.x + sign * turn * 0.38, y: node.anchor.y),
            control2: CGPoint(x: node.anchor.x + sign * turn * 0.68, y: node.junction.y),
            end: elbow
        ))
        if turn < reach {
            branches.append(ChronologyBranch(
                id: node.id, side: node.side, depth: 0, start: elbow,
                control1: elbow, control2: node.junction, end: node.junction
            ))
        }
        branches.append(ChronologyBranch(
            id: node.id, side: node.side, depth: 1, start: node.junction,
            control1: CGPoint(x: node.junction.x + sign * split * 0.12, y: node.junction.y),
            control2: CGPoint(x: node.junction.x + sign * split * 0.12, y: node.attach.y),
            end: node.attach
        ))
    }
}

extension Chronology {
    func layout(in size: CGSize, viewport: ChronologyViewport, card: CGSize = Chronology.defaultCard,
                foldEdges: Bool = false) -> ChronologyFrame {
        let geometry = viewport.geometry(in: size, axis: self, card: card)
        var result = ChronologyFrame(geometry: geometry, totalCount: items.count)
        guard !items.isEmpty else { return result }
        let margin = geometry.pitch + geometry.cardHeight * 0.5
        let threshold = geometry.pitch / geometry.unit

        // Binary search on integer timestamps projected relative to the floating origin, rather
        // than on an imprecisely converted absolute date range.
        func boundary(_ limit: Double) -> Int {
            var lo = 0, hi = times.count
            while lo < hi {
                let mid = lo + (hi - lo) / 2
                let projected = geometry.y(times[mid])
                let sortedY = viewport.reversed ? geometry.height - projected : projected
                if sortedY < limit { lo = mid + 1 } else { hi = mid }
            }
            return lo
        }
        let lower = boundary(-margin)
        let upper = boundary(geometry.height + margin)
        result.hiddenAbove = viewport.reversed ? items.count - upper : lower
        result.hiddenBelow = viewport.reversed ? lower : items.count - upper

        for parity in 0...1 {
            let first = max(0, (lower + 1 - parity) / 2)
            let last = max(0, (upper + 1 - parity) / 2)
            guard first < last else { continue }
            let left = parity == 0
            let inner = left ? geometry.axisX - geometry.width : -geometry.axisX
            let outer = left ? geometry.axisX : geometry.width - geometry.axisX
            let earliest = (inner - geometry.gap - geometry.cardWidth - geometry.bow) / geometry.stride
            let latest = (outer - geometry.gap) / geometry.stride
            let index = sides[parity]
            let end = (last + 2) / 3
            var group = first / 3
            var lane = index.lane(at: group, threshold: threshold)
            while group < end {
                let next = min(end, index.nextBreak(after: group, threshold: threshold))
                let length = Double(next - group)
                // Only positions intersecting the horizontal viewport can produce GPU geometry.
                let startOffset = Int(min(length, max(0, (earliest - lane).rounded(.up))))
                let endOffset = Int(min(length, max(0, (latest - lane).rounded(.down) + 1)))
                let a = max(group * 3, first)
                let b = min(next * 3, last)
                let drawFirst = min(b, max(a, (group + startOffset) * 3))
                let drawLast = max(drawFirst, min(b, (group + endOffset) * 3))
                result.conceal(a..<drawFirst, parity: parity, onLeft: !left)
                for j in drawFirst..<drawLast {
                    let nodeIndex = j * 2 + parity
                    let node = place(index: nodeIndex, lane: lane + Double(j / 3 - group), geometry: geometry)
                    if node.rect.maxY <= 0 { result.hiddenAbove += 1 }
                    else if node.rect.minY >= geometry.height { result.hiddenBelow += 1 }
                    else if node.rect.maxX <= 0 || node.rect.minX >= geometry.width ||
                        (foldEdges && result.opacity(of: node) <= 0) {
                        result.conceal(j..<(j + 1), parity: parity, onLeft: node.rect.midX < geometry.width / 2)
                    } else { result.add(node) }
                }
                result.conceal(drawLast..<b, parity: parity, onLeft: left)
                if next < end { lane = (lane + length) * index.multiplier(next, threshold: threshold) }
                group = next
            }
        }
        result.nodes.sort { viewport.reversed ? $0.index > $1.index : $0.index < $1.index }
        return result
    }

    /// Seek without scanning an entire side. Useful for keyboard navigation and zooming to a distant hit.
    func node(for id: UUID, in size: CGSize, viewport: ChronologyViewport,
              card: CGSize = Chronology.defaultCard) -> ChronologyNode? {
        guard let index = position[id] else { return nil }
        let geometry = viewport.geometry(in: size, axis: self, card: card)
        let lane = sides[index % 2].lane(at: index / 6, threshold: geometry.pitch / geometry.unit)
        return place(index: index, lane: lane, geometry: geometry)
    }

    private func place(index: Int, lane: Double, geometry: ChronologyGeometry) -> ChronologyNode {
        let item = items[index]
        let info = placement(at: index, geometry: geometry, lane: lane)
        let sign = Double(info.side)
        let anchorY = geometry.y(times[index])
        let rowY = anchorY + geometry.direction * info.shift
        let attachX = geometry.axisX + sign * info.distance
        // Keep the turn in the 40 pt gap between outward columns, including their convex bows.
        let stem = min(24, geometry.gap * 0.6)
        let splitX = geometry.axisX + sign * (geometry.gap + lane * geometry.stride - stem)
        // Full bundles have monotone terminal rows (the max of monotone time bounds).
        // Route outside the latest of these rows, mirror for descending time, and approach
        // the leaf in the lane gap. Only one predecessor is needed, even for a distant item.
        let previous = (index / 6) * 6 + index % 2 - 2
        var busY = anchorY
        if previous >= 0 {
            let shift = displacement(at: previous, unit: geometry.unit, pitch: geometry.pitch)
            let channel = geometry.y(times[previous]) + geometry.direction * (shift + geometry.pitch / 2)
            busY = geometry.direction > 0 ? max(anchorY, channel) : min(anchorY, channel)
        }
        let bounds = CGRect(x: attachX - (info.side < 0 ? geometry.cardWidth : 0),
                            y: rowY - geometry.cardHeight * 0.5, width: geometry.cardWidth, height: geometry.cardHeight)
        return ChronologyNode(
            item: item, rect: bounds, anchor: CGPoint(x: geometry.axisX, y: anchorY),
            attach: CGPoint(x: attachX, y: rowY), junction: CGPoint(x: splitX, y: busY),
            side: info.side, lane: Int(lane.rounded()),
            usesRecordedFallback: !recorded && item.occurredMS == nil, timestamp: times[index], index: index
        )
    }
}
