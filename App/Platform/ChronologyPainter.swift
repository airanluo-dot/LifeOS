import AppKit
import LifeCore

@MainActor
private enum AtlasDates {
    private static var formats = [String: DateFormatter]()
    static func label(_ time: Int64, template: String) -> String {
        // The storage domain exceeds Foundation's representable calendar. Never round an outlier into another era.
        guard ChronologyRuler.civilRange.contains(time) else { return String(time) }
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
            for mark in plot.foldMarks {
                let sign = CGFloat(mark.side)
                let color = mark.side < 0 ? tint(0) : tint(1)
                let head = CGPoint(x: axis + sign * 19, y: mark.y)
                let root = CGPoint(x: axis, y: mark.y)
                line(from: root, to: head, 1.5, color)
                for offset: CGFloat in [-3.5, 3.5] {
                    line(from: CGPoint(x: head.x - sign * 4, y: head.y + offset), to: head, 1.5, color)
                }
                circle(root, 3.5, color)
            }
        }
        let highlight = plot.selected
        let opacity = Dictionary(uniqueKeysWithValues: frame.nodes.map { ($0.id, frame.opacity(of: $0)) })
        for tracing in [false, true] {
            for branch in frame.branches {
                let picked = highlight.contains(branch.id) || branch.id == hover
                if tracing != picked { continue }
                let color = branch.side < 0 ? tint(0) : tint(1)
                cg.setAlpha(opacity[branch.id] ?? 1)
                cg.beginPath()
                cg.move(to: branch.start)
                cg.addCurve(to: branch.end, control1: branch.control1, control2: branch.control2)
                cg.setStrokeColor((picked ? NSColor.controlAccentColor : color.withAlphaComponent(stronger ? 0.93 : 0.58)).cgColor)
                cg.setLineWidth(picked ? 2.8 : (branch.depth == 0 ? 2 : 1.5))
                cg.strokePath()
            }
        }
        cg.setAlpha(1)
        for node in frame.nodes {
            let active = highlight.contains(node.id)
            if onAxis {
                let color = active ? NSColor.controlAccentColor : (node.side < 0 ? tint(0) : tint(1))
                circle(node.anchor, active ? 6.2 : 4.7, color)
                circle(node.anchor, active ? 3 : 2.2, paper)
            }
            if node.lane > 0 { circle(node.junction, 2.2, (node.side < 0 ? tint(0) : tint(1))) }
        }
        for node in frame.nodes {
            cg.setAlpha(opacity[node.id] ?? 1)
            drawTimeNode(node, unit: frame.unit)
        }
        cg.setAlpha(1)
    }

    private func drawTicks(_ frame: ChronologyFrame) {
        let x = frame.axisX
        let top = frame.time(atY: 0), bottom = frame.time(atY: plot.size.height)
        let marks = ChronologyRuler.marks(start: min(top,bottom), end: max(top,bottom), unit: frame.unit)
        let labelWidth = min(88, max(58, 0.168 * plot.size.width))
        func tick(_ stamp: Int64, template: String) {
            let y = frame.y(for: stamp)
            guard y >= 12 && y < plot.size.height - 12,
                  !frame.nodes.contains(where: { abs($0.anchor.y - y) <= 16 }),
                  !plot.foldMarks.contains(where: { abs($0.y - y) <= 16 }) else { return }
            line(from: CGPoint(x: 0, y: y), to: CGPoint(x: plot.size.width, y: y),
                 0.6, rule.withAlphaComponent(stronger ? 0.75 : 0.34))
            let pill = CGRect(x: x - labelWidth / 2, y: y - 10, width: labelWidth, height: 20)
            box(pill, radius: 10, fill: paper)
            text(AtlasDates.label(stamp, template: template), in: pill, size: 11, weight: .medium,
                 color: muted, alignment: .center, monospaced: true)
        }
        for mark in marks { tick(mark.time, template: mark.template) }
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
        let side = min(28, max(22, r.width * 0.17))
        let icon = CGRect(x: r.minX + 8, y: r.midY - side / 2, width: side, height: side)
        box(icon, radius: 8, fill: accent.withAlphaComponent(0.105))
        symbol(Kind.symbol(item.kind), in: icon.insetBy(dx: 4, dy: 4), color: accent)
        let label = CGRect(x: icon.maxX + 6, y: r.midY - 19, width: r.maxX - icon.maxX - 13, height: 20)
        text(item.title, in: label, size: 13, weight: .semibold, color: ink)
        var time = label.offsetBy(dx: 0, dy: 18)
        if node.usesRecordedFallback {
            symbol("clock", in: CGRect(x: time.minX, y: time.midY - 5, width: 11, height: 11), color: muted)
            time = CGRect(x: time.minX + 14, y: time.minY, width: time.width - 14, height: time.height)
        }
        let date = itemDate(node.timestamp, unit: unit, width: time.width)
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
