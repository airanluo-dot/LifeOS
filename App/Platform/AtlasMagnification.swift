import AppKit
import CoreText

/// At extreme camera scales a bitmap glyph cache or an offscreen symbol image could
/// exceed the window by many orders of magnitude. Keep the native shaping engine,
/// draw only the intersecting outlines and hand Quartz vector-sized source artwork.
@MainActor
extension AtlasPainter {
    var needsOutlines: Bool {
        let ctm = cg.ctm
        return hypot(ctm.a, ctm.b) > 12
    }

    func outlined(_ string: String, font: NSFont, in rect: CGRect,
                  alignment: NSTextAlignment, color: NSColor) {
        let available = cg.boundingBoxOfClipPath.intersection(rect)
        guard !available.isNull else { return }
        func line(_ text: String) -> CTLine {
            CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
        }
        let original = line(string)
        let fitting = CTLineCreateTruncatedLine(original, Double(rect.width), .end, line("…")) ?? original
        let width = CGFloat(CTLineGetTypographicBounds(fitting, nil, nil, nil))
        let origin = CGPoint(x: alignment == .center ? rect.midX - width / 2 : rect.minX,
                             y: rect.midY + (font.ascender + font.descender) / 2)
        cg.saveGState()
        defer { cg.restoreGState() }
        cg.clip(to: rect)
        cg.translateBy(x: origin.x, y: origin.y)
        cg.scaleBy(x: 1, y: -1)
        cg.setFillColor(color.cgColor)
        let clip = cg.boundingBoxOfClipPath
        // Core Text guarantees an array of CTRun for every line.
        let runs = CTLineGetGlyphRuns(fitting) as! [CTRun]
        for run in runs {
            let attributes = CTRunGetAttributes(run) as NSDictionary
            let face = (attributes[kCTFontAttributeName] as? NSFont ?? font) as CTFont
            let n = CTRunGetGlyphCount(run)
            guard n > 0 else { continue }
            var glyphs = [CGGlyph](repeating: 0, count: n)
            var points = [CGPoint](repeating: .zero, count: n)
            let range = CFRange(location: 0, length: n)
            CTRunGetGlyphs(run, range, &glyphs)
            CTRunGetPositions(run, range, &points)
            for i in 0..<n {
                let p = points[i]
                var transform = CGAffineTransform(translationX: p.x, y: p.y)
                if let path = CTFontCreatePathForGlyph(face, glyphs[i], &transform) {
                    guard path.boundingBox.intersects(clip) else { continue }
                    cg.addPath(path)
                    cg.fillPath()
                } else {
                    // A color emoji may expose artwork but no outline. Render its source
                    // run through a bounded PDF context, using Core Text's own fallback.
                    let box = CTRunGetImageBounds(run, nil, CFRange(location: i, length: 1))
                    if box.intersects(clip), box.width > 0, box.height > 0 {
                        vectorArtwork(in: box, flipped: false) { pdf, _ in
                            pdf.translateBy(x: -box.minX, y: -box.minY)
                            pdf.textPosition = .zero
                            CTRunDraw(run, pdf, CFRange(location: i, length: 1))
                        }
                    }
                }
            }
        }
    }

    /// The PDF stays in memory for the duration of this draw. Fixed local bounds
    /// ensure AppKit never tries to allocate a screen-sized texture for a whole symbol.
    func vectorArtwork(in rect: CGRect, flipped: Bool,
                       draw: (CGContext, CGRect) -> Void) {
        guard rect.width > 0, rect.height > 0, cg.boundingBoxOfClipPath.intersects(rect) else { return }
        let data = NSMutableData()
        var media = CGRect(origin: .zero, size: rect.size)
        guard let writer = CGDataConsumer(data: data as CFMutableData),
              let pdf = CGContext(consumer: writer, mediaBox: &media, nil) else { return }
        pdf.beginPDFPage(nil)
        draw(pdf, media)
        pdf.endPDFPage()
        pdf.closePDF()
        guard let provider = CGDataProvider(data: data as CFData), let doc = CGPDFDocument(provider),
              let page = doc.page(at: 1) else { return }
        cg.saveGState()
        cg.translateBy(x: rect.minX, y: flipped ? rect.maxY : rect.minY)
        if flipped { cg.scaleBy(x: 1, y: -1) }
        cg.drawPDFPage(page)
        cg.restoreGState()
    }
}
