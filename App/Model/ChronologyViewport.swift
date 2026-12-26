import Foundation
import LifeCore

/// Milliseconds never pass through Date/Double as absolute values. Keep a signed time origin and
/// a sub-millisecond remainder so tiny movements still work at the ends of Int64's range.
private struct TimelineMoment: Codable, Equatable, Sendable {
    private static let sign = UInt64(1) << 63
    let whole: Int64
    let fraction: Double

    init(_ stamp: Int64, fraction: Double = 0) {
        whole = stamp
        self.fraction = fraction
    }

    private static func ordinal(_ stamp: Int64) -> UInt64 {
        UInt64(bitPattern: stamp) ^ sign
    }

    private static func stamp(_ ordinal: UInt64) -> Int64 {
        Int64(bitPattern: ordinal ^ sign)
    }

    static func middle(_ first: Int64, _ last: Int64) -> Self {
        let distance = ordinal(last) - ordinal(first)
        return Self(stamp(ordinal(first) + distance / 2), fraction: distance.isMultiple(of: 2) ? 0 : 0.5)
    }

    func distance(to stamp: Int64) -> Double {
        let a = Self.ordinal(whole), b = Self.ordinal(stamp)
        return (b >= a ? Double(b - a) : -Double(a - b)) - fraction
    }

    func shifted(_ amount: Double) -> Self {
        if amount.isNaN { return self }
        // A single pointer gesture can cover more than 2^53 ms. Split off the integer step
        // *before* adding the remainder, or the low bits of the focal instant get rounded away.
        guard abs(amount) < Double(UInt64.max) else { return Self(amount > 0 ? .max : .min) }
        let integral = amount.rounded(.toNearestOrEven)
        let here = Self.ordinal(whole), step = UInt64(abs(integral))
        let (next, overflow) = amount < 0 ? here.subtractingReportingOverflow(step) : here.addingReportingOverflow(step)
        if overflow { return Self(amount > 0 ? .max : .min) }
        let remainder = fraction + (amount - integral)
        // Consistently round a half-millisecond toward the later instant, even across zero.
        let carry: Double = remainder >= 0.5 ? 1 : remainder < -0.5 ? -1 : 0
        if carry < 0, next == .min { return Self(.min) }
        if carry > 0, next == .max { return Self(.max) }
        let result = carry < 0 ? next - 1 : carry > 0 ? next + 1 : next
        return Self(Self.stamp(result), fraction: remainder - carry)
    }
}

/// Window-local state. Zoom is continuous log₂ magnification, with zero equal to this window's fit.
struct ChronologyViewport: Codable, Equatable, Sendable {
    var zoom: Double = 0
    var offsetX: Double = 0
    var reversed = false
    private var moment: TimelineMoment?

    init() {}

    mutating func fit() {
        zoom = 0
        offsetX = 0
        moment = nil
    }

    mutating func reverse(in size: CGSize, on axis: Chronology) {
        reversed.toggle()
    }

    mutating func center(
        on id: UUID, in size: CGSize, axis: Chronology, card: CGSize = Chronology.defaultCard
    ) {
        guard let index = axis.position[id] else { return }
        let scale = geometry(in: size, axis: axis, card: card)
        let point = axis.placement(at: index, geometry: scale)
        let stamp = axis.times[index]
        moment = TimelineMoment(stamp).shifted(
            (point.shift + scale.direction * (scale.originY - scale.height / 2)) / scale.unit
        )
        let x = point.distance + scale.cardWidth / 2
        // Keep the spine visible when the node already fits. An arbitrarily distant branch
        // can be reached directly without walking all intervening columns.
        offsetX = x + scale.cardWidth / 2 + 8 < scale.width / 2 ? 0 : -Double(point.side) * x
    }

    mutating func pan(
        by delta: CGSize, in size: CGSize, on axis: Chronology, card: CGSize = Chronology.defaultCard
    ) {
        guard delta.width.isFinite, delta.height.isFinite else { return }
        let projection = geometry(in: size, axis: axis, card: card)
        offsetX = projection.clampedX(offsetX + Double(delta.width))
        if delta.height != 0 {
            moment = projection.translated(by: -Double(delta.height) * projection.direction / projection.unit)
        }
    }

    mutating func magnify(
        by factor: Double, at point: CGPoint, in size: CGSize, on axis: Chronology,
        card: CGSize = Chronology.defaultCard, tracking id: UUID? = nil
    ) {
        guard factor.isFinite, factor > 0 else { return }
        setZoom(zoom + log2(factor), at: point, in: size, on: axis, card: card, tracking: id)
    }

    mutating func setZoom(
        _ value: Double, at point: CGPoint, in size: CGSize, on axis: Chronology,
        card: CGSize = Chronology.defaultCard, tracking id: UUID? = nil
    ) {
        guard value.isFinite, point.y.isFinite else { return }
        let current = geometry(in: size, axis: axis, card: card)
        let requested = min(current.maximumZoom, max(0, value))
        guard zoom != requested else { return }
        // A gesture over a leaf pins its hit point; a gesture over the axis or
        // empty space pins the date instead. Keyboard navigation explicitly tracks dates.
        let hovered: ChronologyNode?
        if let id {
            hovered = axis.node(for: id, in: size, viewport: self, card: card)
        } else if abs(Double(point.x) - current.axisX) >= current.gap {
            hovered = axis.layout(in: size, viewport: self, card: card, foldEdges: true).node(at: point)
        } else {
            hovered = nil
        }
        zoom = requested
        let target = geometry(in: size, axis: axis, card: card)
        if let hovered {
            let next = axis.placement(at: hovered.index, geometry: target)
            // Do not feed the displaced label position back into the time scale. Compensate
            // the new displacement on every pinch tick, including at the Int64 extrema.
            let vertical = id == nil
                ? next.shift + target.direction * (target.originY - Double(hovered.rect.midY))
                : target.direction * (target.originY - Double(hovered.anchor.y))
            moment = TimelineMoment(hovered.timestamp).shifted(vertical / target.unit)
            offsetX = target.clampedX(Double(hovered.attach.x) - target.width / 2 - Double(next.side) * next.distance)
        } else {
            // Compute the old instant once and solve the inverse projection at the new
            // scale. Subtracting two nearly equal scale factors would accumulate date drift.
            let focal = current.instant(at: Double(point.y))
            moment = focal.shifted(target.direction * (target.originY - Double(point.y)) / target.unit)
        }
        // An explicit fit resets the pan. Reaching the minimum via pinch must never snap a
        // panned timeline to the middle or lose the event under the pointer.
    }

    /// Seek to an exact absolute time. The same moment remains centered when changing the sort direction.
    mutating func seek(to stamp: Int64) {
        moment = TimelineMoment(stamp)
    }

    func geometry(in size: CGSize, axis: Chronology, card: CGSize) -> ChronologyGeometry {
        ChronologyGeometry(size: size, axis: axis, card: card, viewport: self, moment: moment)
    }
}

/// All drawing geometry is relative to the visible screen in logical points.
struct ChronologyGeometry: Sendable {
    let width: Double
    let height: Double
    let cardWidth: Double
    let cardHeight: Double
    let pitch: Double
    let stride: Double
    let gap: Double
    let bow: Double
    let originY: Double
    let axisX: Double
    let direction: Double
    let unit: Double
    let maximumZoom: Double
    private let first: Int64
    private let last: Int64
    private let center: TimelineMoment
    private let limitX: Double

    static func spineGap(for width: Double) -> Double {
        min(92, max(44, width * 0.075))
    }

    /// Fit two complete sets of leaves on each side whenever possible. Narrow windows
    /// keep readable type and fold the next set, rather than drawing cut-off labels.
    static func card(in size: CGSize) -> CGSize {
        let width = max(1, size.width)
        let available = (width / 2 - spineGap(for: width) - 80) / 2
        return CGSize(width: min(184, max(132, available)),
                      height: min(54, max(44, size.height / 11)))
    }

    fileprivate init(size: CGSize, axis: Chronology, card: CGSize, viewport: ChronologyViewport, moment: TimelineMoment?) {
        func dimension(_ value: CGFloat) -> Double {
            value.isFinite ? min(1e12, max(1, Double(value))) : 1
        }

        let width = dimension(size.width), height = dimension(size.height)
        let cardHeight = dimension(card.height), cardWidth = dimension(card.width)
        self.width = width
        self.height = height
        self.cardHeight = cardHeight
        self.cardWidth = cardWidth
        let pitch = cardHeight + min(14, max(10, cardHeight - 40))
        self.pitch = pitch
        bow = 12
        gap = Self.spineGap(for: width)
        stride = cardWidth + bow + 40
        first = axis.times.first ?? 0
        last = axis.times.last ?? first
        let span = max(1, TimelineMoment(first).distance(to: last))
        let room = max(1, height - cardHeight - min(height * 0.08, 32))
        // Each three-leaf bundle can extend one pitch beyond its outer time. At sparse ends
        // the actual envelope is smaller, which returns unused margin to the time axis.
        let conservative = max(1, room - 2 * pitch) / span
        let extents = axis.fitInsets(unit: conservative, pitch: pitch)
        let fitted = max(1, room - extents.top - extents.bottom) / span

        // Keep even an Int64-wide interval within finite vector coordinates on GPU-backed
        // 32-bit drawing surfaces. This is trillions of screen points per single ms.
        maximumZoom = max(0, 42 - log2(fitted))
        let zoom = viewport.zoom.isFinite ? max(0, min(maximumZoom, viewport.zoom)) : 0
        unit = fitted * exp2(zoom)
        direction = viewport.reversed ? -1 : 1
        originY = height / 2 + direction * (extents.top - extents.bottom) / 2
        let midpoint = TimelineMoment.middle(first, last)
        center = moment.flatMap { $0.fraction.isFinite && abs($0.fraction) <= 0.5 ? $0 : nil } ?? midpoint
        limitX = Double(axis.items.count / 6 + 2) * stride + width
        let anchor = viewport.offsetX.isFinite ? min(limitX, max(-limitX, viewport.offsetX)) : 0
        axisX = width / 2 + anchor
    }

    func clampedX(_ x: Double) -> Double {
        x.isFinite ? min(limitX, max(-limitX, x)) : 0
    }

    fileprivate func translated(by delta: Double) -> TimelineMoment {
        let next = center.shifted(delta)
        let padding = height * 0.45 / unit
        if next.distance(to: first) > padding { return TimelineMoment(first).shifted(-padding) }
        if next.distance(to: last) < -padding { return TimelineMoment(last).shifted(padding) }
        return next
    }

    func y(_ time: Int64) -> Double {
        originY + direction * center.distance(to: time) * unit
    }

    fileprivate func instant(at y: Double) -> TimelineMoment {
        if !y.isFinite { return center }
        return center.shifted(direction * (y - originY) / unit)
    }

    func time(_ y: Double) -> Int64 { instant(at: y).whole }
}
