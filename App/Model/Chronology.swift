import Foundation
import LifeCore

/// Routes the sorted stream into left and right bundles of at most three leaves.
/// Thresholds are in milliseconds per pitch, independent of the window size and camera.
struct Chronology: Sendable {
    static let defaultCard = CGSize(width: 184, height: 54)

    /// All temporal orders share the tree's immutable source buffer. Only indices,
    /// time scalars and navigation aids vary between projections.
    struct Items: RandomAccessCollection, Sendable {
        let source: [AtlasItem]
        let order: [Int]

        var startIndex: Int { order.startIndex }
        var endIndex: Int { order.endIndex }
        subscript(index: Int) -> AtlasItem { source[order[index]] }
    }

    let items: Items
    private(set) var recorded: Bool
    let times: [Int64]
    let position: [UUID: Int]
    let sides: [ChronologyRuns]

    init(items: [AtlasItem], recorded: Bool = false, includeFolders: Bool = true) {
        self.recorded = recorded
        func date(_ item: AtlasItem) -> Int64 {
            recorded ? item.recordedMS : item.occurredMS ?? item.recordedMS
        }
        // UUID is the final tie-break, so SQLite page order never decides the visual order.
        var order = includeFolders ? Array(items.indices) : items.indices.filter { items[$0].kind != "folder" }
        order.sort { i, j in
            let a = items[i], b = items[j]
            let lhs = date(a), rhs = date(b)
            if lhs != rhs { return lhs < rhs }
            if a.recordedMS != b.recordedMS { return a.recordedMS < b.recordedMS }
            return a.id < b.id
        }
        self.items = Items(source: items, order: order)
        var stamps = [Int64]()
        stamps.reserveCapacity(order.count)
        var lookup = [UUID: Int](minimumCapacity: order.count)
        for (rank, index) in order.enumerated() {
            stamps.append(date(items[index]))
            lookup[items[index].id] = rank
        }
        times = stamps
        position = lookup
        sides = [ChronologyRuns(times: stamps, parity: 0), ChronologyRuns(times: stamps, parity: 1)]
    }

    /// Undated imports often use recorded time for every leaf. Share the complete
    /// ordering and spacing index while still reporting the actual basis in the UI.
    func byRecordingTime() -> Self {
        if items.allSatisfy({ ($0.occurredMS ?? $0.recordedMS) == $0.recordedMS }) {
            var shared = self
            shared.recorded = true
            return shared
        }
        return Self(items: items.source, recorded: true, includeFolders: items.count == items.source.count)
    }

    func item(id: UUID) -> AtlasItem? {
        position[id].map { items[$0] }
    }

    func timestamp(of item: AtlasItem) -> Int64 {
        recorded ? item.recordedMS : item.occurredMS ?? item.recordedMS
    }

    /// Within a group, take the midpoint between forward and backward minimum-spacing passes.
    /// Only relative differences enter the extrema, preserving nearby instants at enormous zoom.
    func displacement(at index: Int, unit: Double, pitch: Double) -> Double {
        let first = (index / 6) * 6 + index % 2
        let end = min(first + 6, times.count)
        var down = 0.0, up = 0.0
        for other in Swift.stride(from: first, to: end, by: 2) {
            if other < index {
                down = max(down, Double((index - other) / 2) * pitch - gap(times[other], times[index]) * unit)
            } else if other > index {
                up = max(up, Double((other - index) / 2) * pitch - gap(times[index], times[other]) * unit)
            }
        }
        return (down - up) * 0.5
    }

    func fitInsets(unit: Double, pitch: Double) -> (top: Double, bottom: Double) {
        guard let first = times.first, let last = times.last else { return (0, 0) }
        var top = 0.0, bottom = 0.0
        // The outer bounds of successive full bundles are monotone in time. The last bundle
        // may be partial, so inspect one full bundle before it as well.
        for i in times.indices.prefix(2) {
            top = max(top, -displacement(at: i, unit: unit, pitch: pitch) - gap(first, times[i]) * unit)
        }
        for i in times.indices.suffix(8) {
            bottom = max(bottom, displacement(at: i, unit: unit, pitch: pitch) - gap(times[i], last) * unit)
        }
        return (top, bottom)
    }

    /// A leaf can leave its column only if the gap to the preceding leaf exceeds a
    /// pitch. A shorter time span therefore guarantees a rigid run. Bisect longer
    /// runs at one pitch, without maintaining another per-event index.
    func compactEnd(from start: Int, to end: Int, parity: Int, threshold: Double) -> Int {
        let first = times[start * 6 + parity]
        let last = (times.count - 1 - parity) / 2 * 2 + parity
        func compact(through group: Int) -> Bool {
            gap(first, times[min(last, group * 6 + parity + 4)]) <= threshold
        }
        if compact(through: end - 1) { return end }
        if !compact(through: start) { return start }
        var low = start + 1, high = end - 1
        while low < high {
            let mid = low + (high - low) / 2
            if compact(through: mid) { low = mid + 1 }
            else { high = mid }
        }
        return low
    }

    struct Placement {
        let side: Int
        let lane: Double
        let distance: Double
        let shift: Double
    }

    func placement(at index: Int, geometry: ChronologyGeometry, lane supplied: Double? = nil) -> Placement {
        let parity = index % 2
        let side = parity == 0 ? -1 : 1
        let threshold = geometry.pitch / geometry.unit
        var lane = supplied ?? sides[parity].lane(at: index / 6, threshold: threshold)
        let shift = displacement(at: index, unit: geometry.unit, pitch: geometry.pitch)
        let first = index / 6 * 6 + parity
        // Let an isolated later leaf return to the spine even when the first
        // leaf is still blocked. The entire path (anchor and shifted row) must
        // clear both the preceding row and the previous bundle's terminal row.
        if lane > 0, first >= 6, index > first, gap(times[index - 2], times[index]) > threshold {
            func clearance(after earlier: Int) -> Double {
                let prior = displacement(at: earlier, unit: geometry.unit, pitch: geometry.pitch)
                return gap(times[earlier], times[index]) * geometry.unit + min(0, shift) - max(0, prior)
            }
            let room = min(clearance(after: index - 2), clearance(after: first - 2))
            let hold = ChronologyRuns.attenuation(room / geometry.pitch)
            // Interpolate in lane / (1 + lane) so a very distant leaf still
            // moves smoothly through the last few visible columns.
            lane *= hold / (1 + lane * (1 - hold))
        }
        let finish = min(first + 4, first + (times.count - 1 - first) / 2 * 2)
        let spacing = min(
            index == first ? .infinity : gap(times[index - 2], times[index]) * geometry.unit,
            index == finish ? .infinity : gap(times[index], times[index + 2]) * geometry.unit
        )
        let pressure = max(0, 1 - spacing / geometry.pitch)
        let curve = geometry.bow * pressure * (1 - abs(shift) / geometry.pitch)
        return Placement(side: side, lane: lane, distance: geometry.gap + lane * geometry.stride + curve, shift: shift)
    }
}

/// Ordered signed difference, including a range that crosses both Int64 extremes.
private func gap(_ earlier: Int64, _ later: Int64) -> Double {
    Double(UInt64(bitPattern: later) &- UInt64(bitPattern: earlier))
}

/// A maximum tree skips entire runs of congested columns in O(log n). Their widths are analytic,
/// so looking at the far end of a million simultaneous events does not first enumerate those events.
struct ChronologyRuns: Sendable {
    private let count: Int
    private let base: Int
    private let maxima: [Double]
    private let repeated: [Int]

    init(times: [Int64], parity: Int) {
        count = max(0, (times.count - parity + 5) / 6)
        var leaves = 1
        while leaves < count { leaves *= 2 }
        base = leaves
        var tree = [Double](repeating: 0, count: 2 * leaves)
        var repeatCount = [Int](repeating: 1, count: count)
        if count > 1 {
            for group in 1..<count {
                let start = parity + 6 * group
                let end = start - 2
                let middle = gap(times[end], times[start])
                var threshold = middle
                // Solve the nine linear separation inequalities at the boundary of two bundles.
                // At a larger ms-per-pitch than this, the two label envelopes require separate lanes.
                if middle > 0 {
                    for before in 0...2 {
                        let left = gap(times[end - 2 * before], times[end])
                        for after in 0...2 where start + 2 * after < times.count {
                            let right = gap(times[start], times[start + 2 * after])
                            let value = (2 * middle + left + right) / Double(2 + before + after)
                            threshold = min(threshold, value)
                        }
                    }
                }
                tree[leaves + group] = threshold
                if group > 1, threshold == tree[leaves + group - 1] {
                    repeatCount[group] = repeatCount[group - 1] + 1
                }
            }
            for n in (1..<leaves).reversed() { tree[n] = max(tree[n * 2], tree[n * 2 + 1]) }
        }
        maxima = tree
        repeated = repeatCount
    }

    /// The interpolation only begins after separation. The cubic and its first derivative
    /// agree at both endpoints. Under compression every colliding pair is at least one lane apart.
    func multiplier(_ index: Int, threshold: Double) -> Double {
        if index == 0 { return 0 }
        return Self.attenuation(maxima[base + index] / threshold)
    }

    fileprivate static func attenuation(_ ratio: Double) -> Double {
        let t = min(1, max(0, (ratio - 1) / 0.40))
        return min(1, (1 - t) * (1 - t) * (1 + 2 * t))
    }

    private func previousBreak(through index: Int, threshold: Double) -> Int {
        var n = base + index
        if maxima[n] > threshold { return index }
        while n > 1 {
            if !n.isMultiple(of: 2), maxima[n - 1] > threshold {
                n -= 1
                while n < base {
                    n = n * 2 + 1
                    if maxima[n] <= threshold { n -= 1 }
                }
                return n - base
            }
            n /= 2
        }
        return 0
    }

    /// First non-saturated column strictly after this one, or end of stream.
    func nextBreak(after index: Int, threshold: Double) -> Int {
        var n = base + index
        while n > 1 {
            if n.isMultiple(of: 2), maxima[n + 1] > threshold {
                n += 1
                while n < base {
                    n *= 2
                    if maxima[n] <= threshold { n += 1 }
                }
                return n - base
            }
            n /= 2
        }
        return count
    }

    /// x[i] = a[i] * (1 + x[i-1]). Evaluate the suffix backwards, jumping saturated runs.
    /// Equal-interval runs have a closed-form geometric sum. Stop below a subpixel error bound.
    func lane(at index: Int, threshold: Double) -> Double {
        var cursor = index
        var value = 0.0, factor = 1.0
        while cursor > 0 && factor * Double(cursor) > 1e-12 {
            let pivot = previousBreak(through: cursor, threshold: threshold)
            value += Double(cursor - pivot) * factor
            if pivot == 0 { break }
            let a = multiplier(pivot, threshold: threshold)
            if a <= 0 { break }
            let n = repeated[pivot]
            if n == 1 {
                factor *= a
                value += factor
            } else if a == 1 {
                value += Double(n) * factor
            } else if n <= 24 {
                // Short runs cost less to expand than three transcendental functions.
                for _ in 0..<n {
                    factor *= a
                    value += factor
                }
            } else {
                let exponent = log(a) * Double(n)
                value += factor * a * (-expm1(exponent)) / (1 - a)
                factor *= exp(exponent)
            }
            cursor = pivot - n
        }
        return max(0, min(Double(index), value))
    }
}
