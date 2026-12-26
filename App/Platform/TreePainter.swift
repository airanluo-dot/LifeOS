import AppKit
import LifeCore

@MainActor
extension AtlasPainter {
    func drawTree() {
        let layout = plot.layout, view = plot.camera
        let scale = view.scale(in: plot.size, for: layout)
        let anchor = view.screen(.zero, in: plot.size, on: layout)
        let viewport = view.rect(in: plot.size, on: layout)
        guard scale > 0, scale.isFinite, anchor.x.isFinite, anchor.y.isFinite else { return }
        grid(origin: anchor, scale: scale)
        let visible = layout.visible(in: viewport, scale: scale)
        cg.saveGState()
        defer { cg.restoreGState() }
        cg.translateBy(x: anchor.x, y: anchor.y)
        cg.scaleBy(x: scale, y: scale)
        let rootColor = pair(0x236453, 0x63c8ad)
        if viewport.intersects(CGRect(x: -170, y: 0, width: 340, height: 100)) {
            roots(color: rootColor)
        }
        let overview = scale < WorldTree.Layout.overviewScale
        let selectionBounds = viewport.insetBy(dx: -max(105, 6 / scale), dy: -max(55, 6 / scale))
        var active = Set<Int>()
        for id in plot.selected {
            var i = layout.lookup[id]
            while let key = i {
                let node = layout.nodes[key]
                // Ancestors are strictly below this row. Never send an entire
                // ten-thousand-deep path to Quartz when only a few rows are in view.
                if node.center.y > selectionBounds.maxY { break }
                if !active.insert(key).inserted { break }
                i = node.parent
            }
        }
        let links: [Int]
        if overview {
            links = layout.overviewEdges(in: viewport, visible: visible, active: active)
        } else {
            links = layout.edges(through: viewport)
        }
        let palette = (0..<6).map { tint($0) }
        let soft = palette.map { $0.withAlphaComponent(stronger ? 1 : 0.79) }
        let batch = overview || (scale < WorldTree.Layout.pointScale && links.count > 256)
        var drawnStems = Set<WorldTree.Column>()
        // Each compact column can contain thousands of tiny cubic strokes.
        // Keep their actual control points and submit them together per color.
        let twigs = batch ? palette.map { _ in CGMutablePath() } : []
        for index in links {
            let node = layout.nodes[index]
            guard let parent = node.parent else { continue }
            let origin = layout.nodes[parent]
            if batch, let spine = node.spineX {
                let junction = CGPoint(x: spine, y: node.center.y + WorldTree.Node.forkRise)
                let group = twigs[node.color]
                if overview {
                    let column = WorldTree.Column(parent: parent, x: spine)
                    // Draw a complete connector once, even if the first or last leaf
                    // of this column was replaced by a nearby representative.
                    if drawnStems.insert(column).inserted, let span = layout.stems[column] {
                        let trunk = twigs[span.color]
                        let h = (origin.center.y - span.baseY) * 0.44
                        trunk.move(to: origin.center)
                        trunk.addCurve(to: CGPoint(x: spine, y: span.baseY),
                                       control1: CGPoint(x: origin.center.x, y: origin.center.y - h),
                                       control2: CGPoint(x: spine, y: span.baseY + h * 0.75))
                        trunk.addLine(to: CGPoint(x: spine, y: span.tipY))
                    }
                    group.move(to: junction)
                } else if let previous = node.continuationY, !active.contains(index) {
                    group.move(to: CGPoint(x: spine, y: previous))
                    group.addLine(to: junction)
                } else {
                    branch(origin, node, in: viewport, color: palette[node.color],
                           scale: scale, emphasized: active.contains(index))
                    continue
                }
                let sign: CGFloat = node.center.x < spine ? -1 : 1
                group.addCurve(to: node.center, control1: CGPoint(x: spine, y: node.center.y + 10),
                               control2: CGPoint(x: spine + sign * 4, y: node.center.y))
            } else {
                branch(origin, node, in: viewport, color: palette[node.color],
                       scale: scale, emphasized: active.contains(index))
            }
        }
        for key in twigs.indices where !twigs[key].isEmpty {
            cg.addPath(twigs[key])
            cg.setStrokeColor(soft[key].cgColor)
            cg.setLineWidth(max(2.2, 0.85 / scale))
            cg.strokePath()
        }
        // The same world-aligned representative is used for painting and hit testing.
        var indices = visible
        if overview && !plot.selected.isEmpty {
            var drawn = Set(visible)
            for id in plot.selected {
                if let index = layout.lookup[id], selectionBounds.contains(layout.nodes[index].center),
                   drawn.insert(index).inserted { indices.append(index) }
            }
        }
        if batch {
            let root = palette.count, selection = root + 1
            var points = Array(repeating: [CGPoint](), count: palette.count + 2)
            for i in indices {
                let node = layout.nodes[i]
                let selected = node.item.map { plot.selected.contains($0.id) } ?? false
                points[selected ? selection : node.parent == nil ? root : node.color].append(node.center)
            }
            let inks = palette + [rootColor, .controlAccentColor]
            for key in points.indices where !points[key].isEmpty {
                let radius = WorldTree.Layout.pointRadius(scale: scale, selected: key == selection)
                cg.setFillColor(inks[key].cgColor)
                cg.beginPath()
                for (index, point) in points[key].enumerated() {
                    cg.addEllipse(in: CGRect(x: point.x - radius, y: point.y - radius,
                                             width: radius * 2, height: radius * 2))
                    // Bound the number of curves Core Graphics must tessellate at once.
                    if index % 256 == 255 { cg.fillPath(); cg.beginPath() }
                }
                cg.fillPath()
            }
            return
        }
        for index in indices {
            let node = layout.nodes[index]
            let accent = node.parent == nil ? rootColor : palette[node.color]
            let selected = node.item.map { plot.selected.contains($0.id) } ?? false
            if scale < WorldTree.Layout.pointScale {
                let radius = WorldTree.Layout.pointRadius(scale: scale, selected: selected)
                circle(node.center, radius, selected ? .controlAccentColor : accent)
            } else {
                drawTreeNode(node, accent: accent, scale: scale, selected: selected)
            }
        }
    }

    private func branch(_ parent: WorldTree.Node, _ node: WorldTree.Node, in rect: CGRect,
                        color: NSColor, scale: CGFloat, emphasized: Bool) {
        let next = node.center
        let origin = parent.center
        let stroke = color.withAlphaComponent(emphasized || stronger ? 1 : 0.79)
        let width: CGFloat = min(20, 3.0 + node.reach * 3.0 + (parent.parent == nil ? 3 : 0))
        let tip: CGFloat = node.item?.kind == "folder" ? min(8, 2.5 + node.reach) : 2.2
        let asPoint = scale < WorldTree.Layout.pointScale
        if let spine = node.spineX {
            let sign: CGFloat = node.center.x < spine ? -1 : 1
            let y = next.y + WorldTree.Node.forkRise
            let start = CGPoint(x: spine, y: y)
            let end = asPoint ? next : CGPoint(x: next.x - sign * node.width / 2, y: next.y)
            if node.continuationY == nil {
                let junction = CGPoint(x: spine, y: y)
                let h = (origin.y - y) * 0.44
                taper(from: origin, via: CGPoint(x: origin.x, y: origin.y - h),
                      through: CGPoint(x: spine, y: y + h * 0.75), to: junction, width: width, tip: 4.5, color: stroke)
            } else {
                line(from: start, to: CGPoint(x: spine, y: node.continuationY ?? y), max(2.6, 0.8 / scale), stroke)
            }
            cg.setStrokeColor(stroke.cgColor)
            cg.setLineWidth(max(2.2, 0.85 / scale))
            cg.beginPath()
            cg.move(to: start)
            cg.addCurve(to: end, control1: CGPoint(x: spine, y: next.y + 10),
                        control2: CGPoint(x: spine + sign * 4, y: next.y))
            cg.strokePath()
            return
        }
        let end = asPoint ? next : CGPoint(x: next.x, y: node.rect.maxY + 1)
        let height = origin.y - end.y
        let delta = end.x - origin.x
        let bounds = CGRect(x: min(origin.x, end.x) - 24, y: end.y - 8, width: abs(delta) + 48, height: height + 22)
        guard bounds.intersects(rect) else { return }
        let source = asPoint ? origin : CGPoint(x: origin.x, y: origin.y - 11)
        let first = CGPoint(x: source.x + delta * 0.035, y: source.y - height * 0.6)
        let second = CGPoint(x: end.x - delta * 0.065, y: end.y + height * 0.53)
        taper(from: source, via: first, through: second, to: end,
              width: max(width, 0.85 / scale), tip: max(tip, 0.65 / scale), color: stroke)
        if !asPoint {
            // A split leaf is the visual endpoint of a real link, not a selectable synthetic child.
            let sx: CGFloat = delta > 0 ? 1 : -1
            let base = CGPoint(x: end.x - max(-4, min(4, delta * 0.012)), y: end.y + 22)
            leaf(base, dx: sx * 18, dy: -12, color: stroke)
            if node.item?.kind == "folder" {
                leaf(CGPoint(x: base.x, y: base.y - 5), dx: -sx * 13, dy: -12, color: stroke.withAlphaComponent(0.64))
            }
            circle(end, 3.1, color)
        }
    }

    private func taper(from a: CGPoint, via b: CGPoint, through c: CGPoint, to d: CGPoint,
                       width: CGFloat, tip: CGFloat, color: NSColor) {
        // Two matched cubic contours form a tapered stroke. Keeping the normals perpendicular
        // to the tangent also keeps steep, nearly horizontal limbs legible.
        func offset(_ p: CGPoint, _ u: CGPoint, _ v: CGPoint, _ amount: CGFloat) -> CGPoint {
            let l = max(0.0001, hypot(v.x - u.x, v.y - u.y))
            return CGPoint(x: p.x + (u.y - v.y) * amount / l, y: p.y + (v.x - u.x) * amount / l)
        }
        let w0 = width / 2, w1 = width * 0.47, w2 = tip * 0.64, w3 = tip / 2
        cg.beginPath()
        cg.move(to: offset(a, a, b, w0))
        cg.addCurve(to: offset(d, c, d, w3), control1: offset(b, a, c, w1), control2: offset(c, b, d, w2))
        cg.addLine(to: offset(d, c, d, -w3))
        cg.addCurve(to: offset(a, a, b, -w0), control1: offset(c, b, d, -w2), control2: offset(b, a, c, -w1))
        cg.closePath()
        cg.setFillColor(color.cgColor)
        cg.fillPath()
    }

    private func leaf(_ base: CGPoint, dx: CGFloat, dy: CGFloat, color: NSColor) {
        let v = CGPoint(x: base.x + dx, y: base.y + dy)
        cg.setFillColor(color.cgColor)
        cg.beginPath()
        cg.move(to: base)
        cg.addCurve(to: v, control1: CGPoint(x: base.x + dx / 5, y: v.y),
                    control2: CGPoint(x: v.x - dx / 4, y: v.y - 1))
        cg.addCurve(to: base, control1: CGPoint(x: v.x - dx / 4, y: base.y),
                    control2: CGPoint(x: base.x + dx / 3, y: base.y + 1))
        cg.closePath()
        cg.fillPath()
    }

    private func roots(color: NSColor) {
        for direction: CGFloat in [-1, 1] {
            for i in 0..<3 {
                let end = CGPoint(x: direction * [131.0, 80, 32][i], y: [63.0, 74, 85][i])
                taper(from: CGPoint(x: 0, y: 10), via: CGPoint(x: direction * 12, y: 59),
                      through: CGPoint(x: end.x * 0.79, y: end.y - 19), to: end,
                      width: 11 - CGFloat(i), tip: 0.8, color: color.withAlphaComponent(0.49))
            }
        }
    }

    private func drawTreeNode(_ node: WorldTree.Node, accent: NSColor, scale: CGFloat, selected: Bool) {
        let root = node.parent == nil, folder = node.item?.kind == "folder"
        let name = node.item?.title ?? plot.title
        let r = node.rect
        let hot = node.item.map { hover == $0.id } ?? false
        let targeted = node.item.map { drop == $0.id } ?? false
        let fill = root ? pair(0x155646, 0xb3eed9) : surface
        let link = root ? pair(0xffffff, 0x143a30) : accent
        let typeInk = root ? link : ink
        let radius = root ? r.height / 2 : (folder ? 16.0 : 11.0)
        let outline: NSColor = selected || targeted ? .controlAccentColor :
            (hot || stronger || folder ? accent : rule)
        if selected || targeted {
            box(r.insetBy(dx: -5, dy: -5), radius: radius + 5,
                fill: NSColor.controlAccentColor.withAlphaComponent(0.14))
        }
        box(r, radius: radius, fill: fill, border: outline, line: selected || targeted ? 2.4 : (folder ? 1.45 : 1))
        let showToggle = !root && folder && node.descendants > 0
        let compact = scale < 0.64
        let hasIcon = root || scale >= (folder ? 0.5 : 0.56)
        let iconBox = CGRect(x: r.minX + 9, y: r.midY - 13, width: 26, height: 26)
        if hasIcon {
            if !root { box(iconBox, radius: 8, fill: accent.withAlphaComponent(0.115)) }
            symbol(root ? (folder ? "folder.fill" : "tree.fill") : Kind.symbol(node.item?.kind ?? "file"),
                   in: iconBox.insetBy(dx: 3, dy: 3), color: link)
        }
        // At compact sizes the glyph itself would be smaller than ten points.
        // Leave that space to the name. The full kind is still available to VoiceOver.
        let rightInset: CGFloat = showToggle ? 42 : 8
        if !hasIcon && !folder {
            circle(CGPoint(x: r.minX + 10, y: r.midY), 4.5, accent)
        }
        let x = hasIcon ? iconBox.maxX + 4 : r.minX + (folder ? 9 : 20)
        let label = CGRect(x: x, y: r.minY, width: r.maxX - x - rightInset, height: r.height)
        let fontSize: CGFloat = root ? min(30, max(17, 11.5 / scale)) : min(26, max(14, 9.8 / scale))
        text(name, in: label, size: fontSize, weight: root || folder ? .semibold : .medium, color: typeInk)
        if showToggle {
            let button = CGRect(x: r.maxX - 38, y: r.midY - 12, width: 32, height: 24)
            box(button, radius: 11, fill: accent.withAlphaComponent(0.12))
            if !compact {
                let count = node.descendants > 99 ? "99+" : "\(node.descendants)"
                let field = CGRect(x: button.minX + 1, y: button.minY, width: 20, height: button.height)
                text(count, in: field, size: node.descendants > 99 ? 9 : 12,
                     weight: .semibold, color: accent, alignment: .center)
            }
            let x = compact ? button.midX : button.maxX - 7
            let d: CGFloat = compact ? 7.5 : 3.75
            let stroke = max(1.4, 1.15 / scale)
            line(from: CGPoint(x: x - d, y: button.midY), to: CGPoint(x: x + d, y: button.midY), stroke, accent)
            if node.folded {
                line(from: CGPoint(x: x, y: button.midY - d), to: CGPoint(x: x, y: button.midY + d), stroke, accent)
            }
        }
        if let item = node.item {
            if plot.collected.contains(item.ref) { badge(at: CGPoint(x: r.maxX - 4, y: r.minY + 2), color: .controlAccentColor) }
            if item.space == .restricted {
                circle(CGPoint(x: r.minX + 6, y: r.maxY - 2), 8, surface)
                symbol("lock.fill", in: CGRect(x: r.minX, y: r.maxY - 8, width: 12, height: 12), color: muted)
            }
        }
    }
}
