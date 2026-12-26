import AppKit
import LifeCore

/// All geometry is redrawn into the window's current backing scale. Nothing is a magnified bitmap.
@MainActor
struct AtlasPainter {
    let plot: AtlasPlot
    let cg: CGContext
    let hover: UUID?
    let drop: UUID?

    private var tree: Bool { plot.mode == .worldTree }
    var paper: NSColor {
        tree ? pair(0xf8faf8, 0x141c1b) : pair(0xf8f9fc, 0x161a22)
    }
    var surface: NSColor { pair(0xffffff, tree ? 0x24322f : 0x262e3e) }
    var ink: NSColor { pair(0x1a282b, 0xf1f5f5) }
    var muted: NSColor { pair(0x536368, 0xb9c5cb) }
    var rule: NSColor { pair(0xbfcacb, 0x455159) }
    var stronger: Bool { plot.highContrast }

    func pair(_ day: Int, _ night: Int) -> NSColor {
        let hex = plot.dark ? night : day
        return NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255,
                       green: CGFloat((hex >> 8) & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
    }

    func tint(_ n: Int) -> NSColor {
        switch n % 6 {
        case 0: pair(0x087a60, 0x5fdbb1)
        case 1: pair(0x2469b7, 0x81baff)
        case 2: pair(0xaa5b15, 0xffb967)
        case 3: pair(0x8160b1, 0xc2a7ff)
        case 4: pair(0xa84462, 0xff95b7)
        default: pair(0x247e93, 0x65c9da)
        }
    }

    func paint() {
        cg.saveGState()
        defer { cg.restoreGState() }
        cg.setAllowsAntialiasing(true)
        cg.setShouldAntialias(true)
        cg.setLineJoin(.round)
        cg.setLineCap(.round)
        cg.setFillColor(paper.cgColor)
        cg.fill(CGRect(origin: .zero, size: plot.size))
        if let frame = plot.time { drawTime(frame) }
        else { drawTree() }
    }

    func circle(_ p: CGPoint, _ radius: CGFloat, _ color: NSColor) {
        cg.setFillColor(color.cgColor)
        cg.fillEllipse(in: CGRect(x: p.x - radius, y: p.y - radius, width: 2 * radius, height: 2 * radius))
    }

    func box(_ r: CGRect, radius: CGFloat, fill: NSColor, border: NSColor? = nil, line: CGFloat = 1) {
        let path = CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
        cg.addPath(path)
        cg.setFillColor(fill.cgColor)
        if let border {
            cg.setStrokeColor(border.cgColor)
            cg.setLineWidth(line)
            cg.drawPath(using: .fillStroke)
        } else { cg.fillPath() }
    }

    func line(from a: CGPoint, to b: CGPoint, _ width: CGFloat, _ color: NSColor) {
        cg.setLineWidth(width)
        cg.setStrokeColor(color.cgColor)
        cg.beginPath()
        cg.move(to: a)
        cg.addLine(to: b)
        cg.strokePath()
    }

    func text(_ value: String, in r: CGRect, size: CGFloat, weight: NSFont.Weight = .regular,
              color: NSColor, alignment: NSTextAlignment = .left, monospaced: Bool = false) {
        guard r.width > 0, cg.boundingBoxOfClipPath.intersects(r) else { return }
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = .byTruncatingTail
        let font = monospaced ? NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
                              : NSFont.systemFont(ofSize: size, weight: weight)
        let h = ceil(font.ascender - font.descender + font.leading + 2)
        let frame = CGRect(x: r.minX, y: r.midY - h / 2, width: r.width, height: h + 2)
        let clean = String(value.prefix(256)).replacingOccurrences(of: "\n", with: " ")
        if needsOutlines {
            outlined(clean, font: font, in: r, alignment: alignment, color: color)
            return
        }
        (clean as NSString).draw(in: frame, withAttributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
    }

    private struct SymbolKey: Hashable {
        let name: String
        let height: CGFloat
        let color: NSColor
        let dark: Bool
    }

    /// Cache only configured system symbols. Never store a user's title, original,
    /// rendered card or enlarged screenshot. The destination remains vector-scaled.
    private static var symbols: [SymbolKey: NSImage] = [:]

    func symbol(_ name: String, in r: CGRect, color: NSColor) {
        guard cg.boundingBoxOfClipPath.intersects(r) else { return }
        let key = SymbolKey(name: name, height: r.height, color: color, dark: plot.dark)
        let image: NSImage
        if let cached = Self.symbols[key] { image = cached }
        else {
            let config = NSImage.SymbolConfiguration(pointSize: r.height * 0.89, weight: .medium)
                .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
            guard let configured = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(config), configured.size.width > 0, configured.size.height > 0 else { return }
            image = configured
            if Self.symbols.count >= 256 { Self.symbols.removeAll(keepingCapacity: true) }
            Self.symbols[key] = configured
        }
        let k = min(r.width / image.size.width, r.height / image.size.height)
        let size = CGSize(width: image.size.width * k, height: image.size.height * k)
        let target = CGRect(x: r.midX - size.width / 2, y: r.midY - size.height / 2,
                            width: size.width, height: size.height)
        if needsOutlines {
            vectorArtwork(in: target, flipped: true) { pdf, media in
                NSGraphicsContext.saveGraphicsState()
                defer { NSGraphicsContext.restoreGraphicsState() }
                NSGraphicsContext.current = NSGraphicsContext(cgContext: pdf, flipped: false)
                image.draw(in: media, from: .zero, operation: .sourceOver, fraction: 1)
            }
        } else {
            image.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
    }

    func badge(at point: CGPoint, color: NSColor) {
        circle(point, 8.5, surface)
        circle(point, 7.2, color)
        line(from: CGPoint(x: point.x - 3.2, y: point.y), to: CGPoint(x: point.x - 1, y: point.y + 2.2),
             1.65, paper)
        line(from: CGPoint(x: point.x - 1, y: point.y + 2.2), to: CGPoint(x: point.x + 3.1, y: point.y - 2.2),
             1.65, paper)
    }

    func dragPreview(item: AtlasItem, at point: CGPoint) {
        let r = CGRect(x: point.x + 10, y: point.y + 9, width: 158, height: 31)
        box(r, radius: 9, fill: surface, border: NSColor.controlAccentColor)
        text(item.title, in: r.insetBy(dx: 9, dy: 0), size: 12, weight: .medium, color: ink)
    }

    /// Dots establish a spatial reference during panning. Cross-fade successive powers of two
    /// so the grid never jumps in scale or grows to an unbounded number of points.
    func grid(origin: CGPoint, scale: CGFloat) {
        guard !stronger, scale > 0, scale.isFinite else { return }
        let phase = log2(scale) - floor(log2(scale))
        let pitch = 26 * exp2(phase)
        for (spacing, opacity) in [(pitch, 1 - phase), (pitch / 2, phase)] where opacity > 0.02 {
            let x0 = origin.x.truncatingRemainder(dividingBy: spacing)
            let y0 = origin.y.truncatingRemainder(dividingBy: spacing)
            cg.setFillColor(muted.withAlphaComponent(opacity * 0.17).cgColor)
            for y in stride(from: y0, through: plot.size.height, by: spacing) {
                for x in stride(from: x0, through: plot.size.width, by: spacing) {
                    cg.fillEllipse(in: CGRect(x: x - 0.76, y: y - 0.76, width: 1.52, height: 1.52))
                }
            }
        }
    }
}
