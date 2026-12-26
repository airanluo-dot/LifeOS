// Native 1x and 2x artwork for the Finder disk window. Finder draws the two
// real file icons, their names and the alias badge over the clear center.
import AppKit

func color(_ rgb: Int) -> NSColor {
    NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
            green: CGFloat((rgb >> 8) & 255) / 255,
            blue: CGFloat(rgb & 255) / 255, alpha: 1)
}

@MainActor
func drawBackground(scale: Int, to destination: URL) throws {
    let size = NSSize(width: 656, height: 388)
    guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil,
        pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
        let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
        throw CocoaError(.fileWriteUnknown)
    }
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = context
    context.cgContext.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
    let bounds = NSRect(origin: .zero, size: size)
    NSGradient(colors: [color(0xE7F3FF), color(0xF9FCFF), color(0xEDF9FA)])?
        .draw(in: bounds, angle: 83)

    // Leaf-shaped contours echo the LifeOS icon without entering the drop area.
    for mirrored in [false, true] {
        context.cgContext.saveGState()
        if mirrored {
            context.cgContext.translateBy(x: size.width, y: 0)
            context.cgContext.scaleBy(x: -1, y: 1)
        }
        for layer in 0..<3 {
            let step = CGFloat(layer)
            let path = NSBezierPath()
            path.move(to: .zero)
            path.line(to: NSPoint(x: 0, y: 128 - 34 * step))
            path.curve(to: NSPoint(x: 372 - 55 * step, y: 0),
                       controlPoint1: NSPoint(x: 119 + 25 * step, y: 128 - 28 * step),
                       controlPoint2: NSPoint(x: 145 + 7 * step, y: 10 - step * 4))
            path.close()
            color(mirrored ? 0x3186DE : 0x12ADAD).withAlphaComponent(0.075 + 0.04 * step).setFill()
            path.fill()
        }
        context.cgContext.restoreGState()
    }

    func center(_ string: String, top: CGFloat, points: CGFloat, weight: NSFont.Weight, rgb: Int) {
        let label = NSAttributedString(string: string, attributes: [
            .font: NSFont.systemFont(ofSize: points, weight: weight), .foregroundColor: color(rgb)
        ])
        label.draw(at: NSPoint(x: (size.width - label.size().width) / 2,
                               y: size.height - top - label.size().height / 2))
    }
    center("安装 LifeOS", top: 52, points: 27, weight: .semibold, rgb: 0x142F4E)
    center("将 LifeOS 拖到右侧的应用程序文件夹", top: 88, points: 15, weight: .regular, rgb: 0x405D76)
    center("Apple Silicon   ·   macOS 27", top: 321, points: 12, weight: .medium, rgb: 0x526D86)

    let y = size.height - 196
    let arrow = NSBezierPath()
    arrow.lineWidth = 5
    arrow.lineCapStyle = .round
    arrow.lineJoinStyle = .round
    arrow.move(to: NSPoint(x: 293, y: y))
    arrow.line(to: NSPoint(x: 361, y: y))
    arrow.move(to: NSPoint(x: 346, y: y + 15))
    arrow.line(to: NSPoint(x: 361, y: y))
    arrow.line(to: NSPoint(x: 346, y: y - 15))
    color(0x3284D6).setStroke()
    arrow.stroke()

    bitmap.size = size
    guard let png = bitmap.representation(using: .png, properties: [:]) else {
        throw CocoaError(.fileWriteUnknown)
    }
    try png.write(to: destination)
}

// The Swift script interpreter does not infer isolation for top-level calls.
try MainActor.assumeIsolated {
    _ = NSApplication.shared
    let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    try drawBackground(scale: 1, to: directory.appendingPathComponent("Install.png"))
    try drawBackground(scale: 2, to: directory.appendingPathComponent("Install@2x.png"))
}
