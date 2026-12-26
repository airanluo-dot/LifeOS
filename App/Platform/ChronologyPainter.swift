import AppKit
import LifeCore

@MainActor
private enum AtlasDates {
    private static var formats = [String: DateFormatter]()
    static func label(_ time: Int64, template: String) -> String {
        // The storage domain exceeds Foundation's representable calendar. Never round an outlier into another era.
        guard (-62_135_596_800_000...253_402_300_799_999).contains(time) else { return String(time) }
        let cacheKey = template + Locale.current.identifier + TimeZone.current.identifier
        let formatter: DateFormatter
        if let cached = formats[cacheKey] { formatter = cached }
        else {
            let made = DateFormatter()
            made.locale = .current
            made.timeZone = .current
            if template.hasPrefix("!") { made.dateFormat = String(template.dropFirst()) }
            else { made.setLocalizedDateFormatFromTemplate(template) }
            formats[cacheKey] = made
            formatter = made
        }
        return formatter.string(from: time.instant)
    }
}

@MainActor
extension AtlasPainter {
    func drawTime(_ frame: ChronologyFrame) {
        let size = plot.size
        let axis = frame.axisX
        let core = pair(0x3c5976, 0x93b5d7)
        let top: CGFloat = 0, bottom = size.height
        let onAxis = axis >= -50 && axis <= size.width + 50
        if onAxis {
            line(from: CGPoint(x: axis, y: top), to: CGPoint(x: axis, y: bottom), 4, core.withAlphaComponent(0.09))
            line(from: CGPoint(x: axis, y: top), to: CGPoint(x: axis, y: bottom), stronger ? 2 : 1.35, core)
            drawTicks(frame)
        }
        let highlight = plot.selected
        for tracing in [false, true] {
            for branch in frame.branches {
                let picked = highlight.contains(branch.id) || branch.id == hover
                if tracing != picked { continue }
                let color = branch.side < 0 ? tint(0) : tint(1)
                cg.beginPath()
                cg.move(to: branch.start)
                cg.addCurve(to: branch.end, control1: branch.control1, control2: branch.control2)
                cg.setStrokeColor((picked ? NSColor.controlAccentColor : color.withAlphaComponent(stronger ? 0.93 : 0.58)).cgColor)
                cg.setLineWidth(picked ? 2.8 : (branch.depth == 0 ? 2 : 1.5))
                cg.strokePath()
            }
        }
        for node in frame.nodes {
            let active = highlight.contains(node.id)
            if onAxis {
                let color = active ? NSColor.controlAccentColor : (node.side < 0 ? tint(0) : tint(1))
                circle(node.anchor, active ? 6.2 : 4.7, color)
                circle(node.anchor, active ? 3 : 2.2, paper)
            }
            if node.lane > 0 { circle(node.junction, 2.2, (node.side < 0 ? tint(0) : tint(1))) }
        }
        for node in frame.nodes { drawTimeNode(node, unit: frame.unit) }
    }

    private func drawTicks(_ frame: ChronologyFrame) {
        let x = frame.axisX
        let target = 78 / frame.unit
        let candidates: [Int64] = [
            1, 2, 5, 10, 20, 50, 100, 200, 500, 1_000, 2_000, 5_000, 10_000, 15_000, 30_000,
            60_000, 120_000, 300_000, 600_000, 900_000, 1_800_000, 3_600_000, 7_200_000,
            10_800_000, 21_600_000, 43_200_000, 86_400_000, 172_800_000, 604_800_000, 1_209_600_000,
            2_592_000_000, 5_184_000_000, 7_776_000_000, 15_552_000_000, 31_536_000_000, 63_072_000_000,
            157_680_000_000, 315_360_000_000, 1_576_800_000_000, 3_153_600_000_000, 31_536_000_000_000
        ]
        let step = candidates.first(where: { Double($0) >= target }) ?? candidates.last!
        let start = min(frame.time(atY: 0), frame.time(atY: plot.size.height))
        let template: String
        switch step {
        case 0..<1_000: template = "!ss.SSS"
        case 1_000..<60_000: template = "!HH:mm:ss"
        case 60_000..<86_400_000: template = "!HH:mm"
        case 86_400_000..<2_592_000_000: template = "MMMd"
        case 2_592_000_000..<31_536_000_000: template = "MMMy"
        default: template = "y"
        }
        let first = start - (start % step)
        let labelWidth = min(88, max(58, 0.168 * plot.size.width))
        func tick(_ stamp: Int64) {
            let y = frame.y(for: stamp)
            guard y >= 12 && y < plot.size.height - 12,
                  !frame.nodes.contains(where: { abs($0.anchor.y - y) <= 16 }) else { return }
            line(from: CGPoint(x: 0, y: y), to: CGPoint(x: plot.size.width, y: y),
                 0.6, rule.withAlphaComponent(stronger ? 0.75 : 0.34))
            let pill = CGRect(x: x - labelWidth / 2, y: y - 10, width: labelWidth, height: 20)
            box(pill, radius: 10, fill: paper)
            text(AtlasDates.label(stamp, template: template), in: pill, size: 11, weight: .medium,
                 color: muted, alignment: .center, monospaced: true)
        }
        var stamp = first
        let count = min(256, Int(plot.size.height / 24) + 8)
        for _ in 0..<count {
            tick(stamp)
            let addition = stamp.addingReportingOverflow(step)
            if addition.overflow { break }
            stamp = addition.partialValue
        }
    }

    private func drawTimeNode(_ node: ChronologyNode, unit: Double) {
        let item = node.item
        let accent = node.side < 0 ? tint(0) : tint(1)
        let active = plot.selected.contains(item.id)
        let hot = hover == item.id
        let border = active ? NSColor.controlAccentColor : (hot || stronger ? accent : rule.withAlphaComponent(0.74))
        let r = node.rect
        if active {
            box(r.insetBy(dx: -3, dy: -3), radius: 15, fill: NSColor.controlAccentColor.withAlphaComponent(0.15))
        }
        box(r, radius: 12, fill: surface, border: border, line: active ? 2 : 0.95)
        let icon = CGRect(x: r.minX + 9, y: r.midY - 14, width: 28, height: 28)
        box(icon, radius: 9, fill: accent.withAlphaComponent(0.105))
        symbol(Kind.symbol(item.kind), in: icon.insetBy(dx: 5, dy: 5), color: accent)
        let label = CGRect(x: r.minX + 45, y: r.minY + 6, width: r.width - 52, height: 20)
        text(item.title, in: label, size: 13, weight: .semibold, color: ink)
        let date = itemDate(node.timestamp, unit: unit, width: label.width)
        var time = label.offsetBy(dx: 0, dy: 19)
        if node.usesRecordedFallback {
            symbol("clock", in: CGRect(x: time.minX, y: time.midY - 5, width: 11, height: 11), color: muted)
            time = CGRect(x: time.minX + 14, y: time.minY, width: time.width - 14, height: time.height)
        }
        text(date, in: time, size: 11, weight: .regular, color: muted, monospaced: true)
        if plot.collected.contains(item.ref) { badge(at: CGPoint(x: r.maxX - 3, y: r.minY + 3), color: .controlAccentColor) }
        if item.space == .restricted {
            circle(CGPoint(x: r.minX + 8, y: r.maxY - 5), 8, surface)
            symbol("lock.fill", in: CGRect(x: r.minX + 2, y: r.maxY - 11, width: 12, height: 12), color: muted)
        }
    }

    private func itemDate(_ stamp: Int64, unit: Double, width: CGFloat) -> String {
        let format: String
        if unit >= 0.03 { format = "!HH:mm:ss.SSS" }
        else if unit >= 0.0006 { format = "!HH:mm:ss" }
        else if unit * 31_536_000_000 < plot.size.height { format = "!yyyy-MM-dd" }
        else { format = width < 95 ? "!MM-dd HH:mm" : "!MMM d, HH:mm" }
        return AtlasDates.label(stamp, template: format)
    }
}
