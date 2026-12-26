#if os(macOS)
import AppKit
import Foundation
import LifeCore
import Testing
@testable import LifeWorkspace

/// The packaged app draws into an NSView. This suite exercises the same painter on
/// an actual Core Graphics bitmap context, independently of window focus or timing.
@MainActor
@Suite("Native vector renderer", .serialized)
struct AtlasRenderTests {
    private let size = CGSize(width: 940, height: 590)

    private func row(_ n: Int, at time: Int64 = 0) -> AtlasItem {
        AtlasItem(ref: Reference(library: library, object: UUID(), revision: UUID()),
                  title: "课堂讨论资料 \(n)", kind: "audio", occurredMS: time, recordedMS: Int64(n))
    }
    private let library = UUID()

    private func context() throws -> CGContext {
        _ = NSApplication.shared
        let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let result = try #require(CGContext(data: nil, width: Int(size.width), height: Int(size.height),
                                            bitsPerComponent: 8, bytesPerRow: Int(size.width) * 4,
                                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info))
        result.translateBy(x: 0, y: size.height)
        result.scaleBy(x: 1, y: -1)
        return result
    }

    private func paint(_ plot: AtlasPlot, in context: CGContext) {
        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        defer { NSGraphicsContext.current = previous }
        AtlasPainter(plot: plot, cg: context, hover: nil, drop: nil).paint()
        context.flush()
    }

    private func ink(in context: CGContext, region: CGRect) throws -> Int {
        let p = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        var count = 0
        let rect = region.intersection(CGRect(origin: .zero, size: size))
        try #require(!rect.isNull)
        for y in Int(rect.minY)..<Int(rect.maxY) {
            for x in Int(rect.minX)..<Int(rect.maxX) {
                let i = context.bytesPerRow * (context.height - 1 - y) + 4 * x
                if p[i + 3] > 230 && min(p[i], p[i + 1], p[i + 2]) < 145 { count += 1 }
            }
        }
        return count
    }

    private func tree(_ layout: WorldTree.Layout, _ camera: TreeViewport) -> AtlasPlot {
        AtlasPlot(mode: .worldTree, layout: layout, camera: camera, time: nil, foldMarks: [], title: "Samples",
                  selected: [], primary: nil, collected: [], highContrast: false, dark: false, size: size)
    }

    @Test func glyphAndSystemSymbolRemainVisibleAtHighMagnification() throws {
        let context = try context()
        let item = row(0)
        let layout = try WorldTree([item]).layout()
        let node = try #require(layout.node(item.id))
        var camera = TreeViewport()
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        for x in [node.center.x, node.rect.minX + 23] {
            camera.center = CGPoint(x: x, y: node.center.y)
            for scale in [2.0, 14.0, 32.0, 1e6, 1e10] {
                camera.exponent = log2(scale / camera.fitScale(in: size, for: layout))
                let plot = tree(layout, camera)
                paint(plot, in: context)
                #expect(plot.hit(center)?.item.ref == item.ref)
                if scale <= 32 {
                    let w = min(size.width - 6, 18 * scale)
                    let roi = CGRect(x: center.x - w / 2, y: center.y - w / 2, width: w, height: w)
                    let count = try ink(in: context, region: roi)
                    #expect(count > 8, "No artwork at \(x), scale \(scale)")
                }
            }
        }
        camera.fit()
        paint(tree(layout, camera), in: context)
        #expect(try ink(in: context, region: CGRect(origin: .zero, size: size)) > 1200)
    }

    @Test func foldedTimelineUsesTheSameHitGeometryAsTheCards() throws {
        let context = try context()
        let rows = (0..<12_000).map { row($0) }
        let axis = Chronology(items: rows)
        let layout = try WorldTree([]).layout()
        let card = ChronologyGeometry.card(in: size)
        var camera = ChronologyViewport()
        for reverse in [false, true] {
            camera.reversed = reverse
            for i in [0, rows.count - 2, rows.count - 1] {
                camera.center(on: rows[i].id, in: size, axis: axis, card: card)
                let frame = axis.layout(in: size, viewport: camera, card: card, foldEdges: true)
                let plot = AtlasPlot(mode: .superTimeline, layout: layout, camera: .init(), time: frame,
                                     foldMarks: frame.foldMarks(on: axis), title: "Test", selected: [rows[i].id],
                                     primary: rows[i].ref, collected: [], highContrast: true, dark: false, size: size)
                paint(plot, in: context)
                let rect = try #require(frame.nodes.first(where: { $0.id == rows[i].id })?.rect)
                let point = CGPoint(x: rect.midX, y: rect.midY)
                #expect(plot.hit(point)?.item.ref == rows[i].ref)
                #expect(try ink(in: context, region: rect.insetBy(dx: 5, dy: 5)) > 70)
            }
        }
    }


    @Test func accessibilityButtonsKeepIdentityFollowTheCameraAndReleaseOldActions() throws {
        let _ = try context()
        let item = row(0)
        let layout = try WorldTree([item]).layout()
        var camera = TreeViewport()
        let view = AtlasDocumentView(frame: CGRect(origin: .zero, size: size))
        var received: AtlasAction?
        view.perform = { received = $0 }
        view.plot = tree(layout, camera)
        let first = try #require(view.accessibilityChildren()?.first as? NSAccessibilityElement)
        #expect(first.accessibilityLabel() == item.title)
        #expect(first.accessibilityPerformPress())
        #expect(received == .open(item.ref))
        let a = first.accessibilityFrameInParentSpace()
        camera.pan(by: CGSize(width: 13, height: 4), in: size, on: layout)
        view.plot = tree(layout, camera)
        let moved = try #require(view.accessibilityChildren()?.first as? NSAccessibilityElement)
        #expect(first === moved)
        let b = moved.accessibilityFrameInParentSpace()
        #expect(abs(b.minX - a.minX - 13) < 0.01)
        #expect(abs(b.minY - a.minY - 4) < 0.01)
        camera.pan(by: CGSize(width: 1800, height: 0), in: size, on: layout)
        view.plot = tree(layout, camera)
        #expect(view.accessibilityChildren()?.isEmpty == true)
        received = nil
        #expect(!first.accessibilityPerformPress())
        #expect(received == nil)
    }


    @Test func nativeOverviewSample() throws {
        let requested = Int(ProcessInfo.processInfo.environment["LIFEOS_RENDER_SCALE"] ?? "") ?? 256
        let count = min(1_000_000, max(100, requested))
        let context = try context()
        let layout = try WorldTree((0..<count).map { row($0) }).layout()
        var time: [Double] = []
        for i in 0...20 {
            var camera = TreeViewport()
            camera.pan(by: CGSize(width: i - 10, height: i / 2), in: size, on: layout)
            let plot = tree(layout, camera)
            let start = DispatchTime.now().uptimeNanoseconds
            autoreleasepool { paint(plot, in: context) }
            if i > 0 { time.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6) }
        }
        if let output = ProcessInfo.processInfo.environment["LIFEOS_RENDER_OUTPUT"] {
            let snapshot = try #require(context.makeImage())
            let encoded = try #require(NSBitmapImageRep(cgImage: snapshot).representation(using: .png, properties: [:]))
            let file = URL(fileURLWithPath: output).appendingPathComponent("TreeOverview-\(count).png")
            try encoded.write(to: file, options: .withoutOverwriting)
        }
        let camera = TreeViewport()
        let visible = layout.visible(in: camera.rect(in: size, on: layout), scale: camera.scale(in: size, for: layout))
        print("Native tree at fit, N=\(count), drawn representatives=\(visible.count)")
        time.sort()
        #expect(try ink(in: context, region: CGRect(origin: .zero, size: size)) > 200)
        print("Native Quartz offscreen 940x590, N=\(count), P50-ms=\(time[9]), P95-ms=\(time[18])")
    }
}
#endif
