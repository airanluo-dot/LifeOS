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

/// Identical visibility over a run of three-leaf bundles. At a vertical edge only some
/// rows of a million simultaneous leaves may intersect the window. A three-bit mask
/// preserves those exact positions without allocating a range per visible row.
struct ChronologyFold: Equatable, Sendable {
    fileprivate let groups: Range<Int>
    fileprivate let rows: Int
    let parity: Int
    let onLeft: Bool
    var count: Int { groups.count * rows.nonzeroBitCount }

    func index(_ offset: Int) -> Int {
        let (group, slot) = offset.quotientAndRemainder(dividingBy: rows.nonzeroBitCount)
        var mask = rows
        for _ in 0..<slot { mask &= mask - 1 }
        return (groups.lowerBound + group) * 6 + mask.trailingZeroBitCount * 2 + parity
    }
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
    private var nearestLeft = Double.infinity
    private var nearestRight = Double.infinity
    fileprivate(set) var hiddenLeft = 0
    fileprivate(set) var hiddenRight = 0
    fileprivate(set) var hiddenAbove = 0
    fileprivate(set) var hiddenBelow = 0

    fileprivate init(geometry: ChronologyGeometry, totalCount: Int) {
        self.geometry = geometry
        self.totalCount = totalCount
    }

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
        let margin = min(node.rect.minX, geometry.width - node.rect.maxX)
        let target = min(6, (geometry.width - geometry.cardWidth) / 2)
        let fade = max(0, min(1, (margin - target + 18) / 18))
        return fade * fade * (3 - 2 * fade)
    }

    fileprivate mutating func conceal(_ groups: Range<Int>, rows: Int, parity: Int, onLeft: Bool,
                                      firstLane: Double, axis: Chronology) {
        guard !groups.isEmpty, rows != 0 else { return }
        // Only the inner/outer endpoint of a *saturated* run can be nearest. Adjacent
        // runs can bend back towards the spine, so measure before merging their masks.
        let outward = onLeft == (parity == 0)
        let closest = outward ? groups.lowerBound : groups.upperBound - 1
        let lane = firstLane + Double(closest - groups.lowerBound)
        var distance = Double.infinity
        for slot in 0..<3 where rows & (1 << slot) != 0 {
            let k = closest * 6 + slot * 2 + parity
            let leaf = axis.placement(at: k, geometry: geometry, lane: lane)
            let center = geometry.axisX + Double(leaf.side) * (leaf.distance + geometry.cardWidth / 2)
            distance = min(distance, geometry.cardWidth / 2 + (onLeft ? -center : center - geometry.width))
        }
        if onLeft {
            hiddenLeft += groups.count * rows.nonzeroBitCount
            nearestLeft = min(nearestLeft, distance)
        } else {
            hiddenRight += groups.count * rows.nonzeroBitCount
            nearestRight = min(nearestRight, distance)
        }
        if let prior = folds.last, prior.parity == parity, prior.onLeft == onLeft,
           prior.groups.upperBound == groups.lowerBound, prior.rows == rows {
            folds[folds.count - 1] = ChronologyFold(groups: prior.groups.lowerBound..<groups.upperBound,
                                                   rows: rows, parity: parity, onLeft: onLeft)
        } else {
            folds.append(ChronologyFold(groups: groups, rows: rows, parity: parity, onLeft: onLeft))
        }
    }

    /// Only *visible* marks suppress nearby projections. Binary search skips both
    /// offscreen anchors and coincident time points without scanning every leaf.
    func foldMarks(on axis: Chronology) -> [ChronologyFoldMark] {
        var marks: [ChronologyFoldMark] = []
        let low = geometry.direction > 0 ? 0 : -geometry.height
        let high = geometry.direction > 0 ? geometry.height : 0
        var next = [low, low]
        for fold in folds {
            var k = 0
            while k < fold.count && next[fold.parity] <= high {
                var upper = fold.count
                while k < upper {
                    let mid = k + (upper - k) / 2
                    let t = axis.times[fold.index(mid)]
                    if geometry.y(t) * geometry.direction < next[fold.parity] { k = mid + 1 }
                    else { upper = mid }
                }
                guard k < fold.count else { break }
                let y = geometry.y(axis.times[fold.index(k)])
                if y * geometry.direction > high { break }
                marks.append(ChronologyFoldMark(y: y, side: fold.parity == 0 ? -1 : 1))
                next[fold.parity] = y * geometry.direction + 6
                k += 1
            }
        }
        return marks
    }

    /// Advance at least to the nearest hidden card. Restrict travel to keep that
    /// same card visible even if the window is narrower than two columns.
    func step(onLeft: Bool, axis: Chronology) -> CGSize? {
        let distance = onLeft ? nearestLeft : nearestRight
        guard distance.isFinite else { return nil }
        let room = geometry.width - geometry.cardWidth
        let pad = min(16, room / 2)
        let advance = min(distance + room - pad, max(geometry.stride, distance + pad))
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
        let threshold = geometry.pitch / geometry.unit
        let half = geometry.cardHeight * 0.5

        // At a fixed row within a bundle, both the forward and backward spacing bounds
        // advance monotonically. In the final partial bundle removing future constraints
        // can only increase a remaining row's position. Find exact visible ranges per row,
        // not just a time band, so horizontal counts stay invariant during vertical clipping.
        func rowRange(start: Int, count: Int) -> Range<Int> {
            func boundary(ending: Bool) -> Int {
                var lo = 0, hi = count
                while lo < hi {
                    let middle = lo + (hi - lo) / 2
                    let index = middle * 6 + start
                    let shift = displacement(at: index, unit: geometry.unit, pitch: geometry.pitch)
                    let y = geometry.y(times[index]) + geometry.direction * shift
                    let above = y - half + geometry.cardHeight <= 0
                    let below = y - half >= geometry.height
                    let preceding = viewport.reversed ? below : above
                    let following = viewport.reversed ? above : below
                    if ending ? !following : preceding { lo = middle + 1 }
                    else { hi = middle }
                }
                return lo
            }
            return boundary(ending: false)..<boundary(ending: true)
        }

        for parity in 0...1 {
            var spans = [Range<Int>]()
            var cuts = [Int]()
            for slot in 0..<3 {
                let start = slot * 2 + parity
                let count = max(0, (times.count - start + 5) / 6)
                let span = rowRange(start: start, count: count)
                spans.append(span)
                if !span.isEmpty {
                    cuts.append(span.lowerBound)
                    cuts.append(span.upperBound)
                }
                result.hiddenAbove += viewport.reversed ? count - span.upperBound : span.lowerBound
                result.hiddenBelow += viewport.reversed ? span.lowerBound : count - span.upperBound
            }
            guard !cuts.isEmpty else { continue }
            cuts.sort()
            let left = parity == 0
            let inner = left ? geometry.axisX - geometry.width : -geometry.axisX
            let outer = left ? geometry.axisX : geometry.width - geometry.axisX
            let earliest = (inner - geometry.gap - geometry.cardWidth - geometry.bow) / geometry.stride
            let latest = (outer - geometry.gap) / geometry.stride
            let index = sides[parity]
            var group = cuts[0]
            var lane = index.lane(at: group, threshold: threshold)
            let end = cuts[cuts.count - 1]
            while group < end {
                let cut = cuts.first { $0 > group } ?? end
                let runEnd = min(cut, index.nextBreak(after: group, threshold: threshold))
                // A sparse trailing row can be visible even when its original column is not.
                // Inspect such a bundle individually. Rigid runs keep analytic horizontal bounds.
                let compact = compactEnd(from: group, to: runEnd, parity: parity, threshold: threshold)
                let individual = compact == group
                let next = individual ? group + 1 : compact
                let length = Double(next - group)
                let rows = spans.indices.reduce(0) { mask, slot in
                    spans[slot].contains(group) ? mask | (1 << slot) : mask
                }
                let a = individual ? group : group + Int(min(length, max(0, (earliest - lane).rounded(.up))))
                let b = individual ? next : group + Int(min(length, max(0, (latest - lane).rounded(.down) + 1)))
                result.conceal(group..<a, rows: rows, parity: parity, onLeft: !left, firstLane: lane, axis: self)
                for g in a..<b {
                    let x = lane + Double(g - group)
                    var hiddenLeft = 0, hiddenRight = 0
                    for slot in 0..<3 where rows & (1 << slot) != 0 {
                        let node = place(index: g * 6 + slot * 2 + parity, lane: x, geometry: geometry)
                        if node.rect.maxX <= 0 || node.rect.minX >= geometry.width ||
                            (foldEdges && result.opacity(of: node) <= 0) {
                            if node.rect.midX < geometry.width / 2 { hiddenLeft |= 1 << slot }
                            else { hiddenRight |= 1 << slot }
                        } else { result.add(node) }
                    }
                    // After a leaf moves inward the same bundle can straddle both edges.
                    // Keep folded rows in time order for the mark iterator's binary search.
                    let hidden = hiddenLeft | hiddenRight
                    if hiddenLeft != 0 && hiddenRight != 0 {
                        for slot in 0..<3 where hidden & (1 << slot) != 0 {
                            result.conceal(g..<(g + 1), rows: 1 << slot, parity: parity,
                                           onLeft: hiddenLeft & (1 << slot) != 0, firstLane: x, axis: self)
                        }
                    } else {
                        result.conceal(g..<(g + 1), rows: hidden, parity: parity, onLeft: hiddenLeft != 0,
                                       firstLane: x, axis: self)
                    }
                }
                result.conceal(b..<next, rows: rows, parity: parity, onLeft: left,
                               firstLane: lane + Double(b - group), axis: self)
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
        let splitX = geometry.axisX + sign * (geometry.gap + info.lane * geometry.stride - stem)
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
            side: info.side, lane: Int(info.lane.rounded()),
            usesRecordedFallback: !recorded && item.occurredMS == nil, timestamp: times[index], index: index
        )
    }
}
