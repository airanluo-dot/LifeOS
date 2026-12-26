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

struct ChronologyFrame: Sendable {
    fileprivate let geometry: ChronologyGeometry
    let totalCount: Int
    fileprivate(set) var nodes = [ChronologyNode]()
    fileprivate(set) var branches = [ChronologyBranch]()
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

    fileprivate mutating func add(_ node: ChronologyNode) {
        nodes.append(node)
        let sign = CGFloat(node.side)
        let reach = abs(node.junction.x - node.anchor.x)
        let split = abs(node.attach.x - node.junction.x)
        // Finish turning before the nearest card starts. Distant leaves at the same
        // timestamp share a trunk in the gap between the two inner rows, never under a label.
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
            control1: CGPoint(x: node.junction.x + sign * split * 0.46, y: node.junction.y),
            control2: CGPoint(x: node.attach.x - sign * split * 0.50, y: node.attach.y),
            end: node.attach
        ))
    }
}

extension Chronology {
    func layout(in size: CGSize, viewport: ChronologyViewport, card: CGSize = Chronology.defaultCard) -> ChronologyFrame {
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
                let inward = drawFirst - a, outward = b - drawLast
                result.hiddenLeft += left ? outward : inward
                result.hiddenRight += left ? inward : outward
                for j in drawFirst..<drawLast {
                    let nodeIndex = j * 2 + parity
                    let node = place(index: nodeIndex, lane: lane + Double(j / 3 - group), geometry: geometry)
                    if node.rect.maxX <= 0 { result.hiddenLeft += 1 }
                    else if node.rect.minX >= geometry.width { result.hiddenRight += 1 }
                    else if node.rect.maxY <= 0 { result.hiddenAbove += 1 }
                    else if node.rect.minY >= geometry.height { result.hiddenBelow += 1 }
                    else { result.add(node) }
                }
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
        let splitX = geometry.axisX + sign * (geometry.gap * 0.40 + lane * geometry.stride)
        // Shared stems pass between the inner rows. The anchor itself always remains on its exact time.
        let busY = anchorY - geometry.direction * min(1, lane) * geometry.pitch * 0.5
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
