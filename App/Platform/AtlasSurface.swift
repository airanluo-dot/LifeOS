import AppKit
import LifeCore
import SwiftUI

struct AtlasPlot {
    let mode: Destination
    let layout: WorldTree.Layout
    let camera: TreeViewport
    let time: ChronologyFrame?
    let foldMarks: [ChronologyFoldMark]
    let title: String
    let selected: Set<UUID>
    let primary: Reference?
    let collected: Set<Reference>
    let highContrast: Bool
    let dark: Bool
    let size: CGSize
    var usesRecordedTime = false

    func hit(_ point: CGPoint) -> (item: AtlasItem, disclosure: Bool)? {
        if let time { return time.node(at: point).map { ($0.item, false) } }
        let p = camera.document(point, in: size, on: layout)
        let scale = camera.scale(in: size, for: layout)
        return layout.hit(p, scale: scale, selected: selected)
    }
}

/// SwiftUI owns the document and camera. AppKit supplies exact cursor positions, high resolution
/// wheel deltas, magnification, first responder behavior and macOS contextual menus.
struct AtlasSurface: NSViewRepresentable {
    let plot: AtlasPlot
    let perform: (AtlasAction) -> Void

    func makeNSView(context: Context) -> AtlasDocumentView { AtlasDocumentView() }
    static func dismantleNSView(_ view: AtlasDocumentView, coordinator: ()) {
        view.plot = nil
        view.perform = nil
        view.semantics.removeChildren()
    }

    func updateNSView(_ view: AtlasDocumentView, context: Context) {
        view.plot = plot
        view.perform = perform
        view.setAccessibilityLabel(plot.mode.title)
        let visibleCount = plot.layout.nodes.count - (plot.layout.scope == nil ? 1 : 0)
        view.setAccessibilityValue(fmt("%lld items", plot.time?.totalCount ?? max(0, visibleCount)))
        view.needsDisplay = true
    }
}

@MainActor
final class AtlasDocumentView: NSView {
    var plot: AtlasPlot? { didSet { semantics.invalidate() } }
    var perform: ((AtlasAction) -> Void)?
    private var tracking: NSTrackingArea?
    private var down: CGPoint?
    private var previous = CGPoint.zero
    private var dragging = false
    private var source: AtlasItem?
    private var hovered: UUID?
    private var drop: Reference?

    let semantics = AtlasAccessibility()

    override func accessibilityChildren() -> [Any]? {
        guard let plot else { return [] }
        return semantics.children(in: self, plot: plot)
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("atlas.canvas")
        setAccessibilityHelp(tr("Pinch or scroll to zoom. Drag the background to pan. Use the item list for keyboard navigation."))
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let plot, let cg = NSGraphicsContext.current?.cgContext else {
            NSColor.textBackgroundColor.setFill()
            dirtyRect.fill()
            return
        }
        let painter = AtlasPainter(plot: plot, cg: cg, hover: hovered, drop: drop?.object)
        painter.paint()
        if let source, dragging {
            painter.dragPreview(item: source, at: previous)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow,
                                  .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    private func position(_ event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }

    override func magnify(with event: NSEvent) {
        let factor = 1.0 + Double(event.magnification)
        guard factor > 0, factor != 1 else { return }
        perform?(.zoom(factor, position(event)))
    }

    override func smartMagnify(with event: NSEvent) {
        let point = position(event)
        if let hit = plot?.hit(point) {
            perform?(.locate(hit.item.ref))
        } else { perform?(.fit) }
    }

    override func scrollWheel(with event: NSEvent) {
        let flags = event.modifierFlags
        let x = event.scrollingDeltaX, y = event.scrollingDeltaY
        if !event.hasPreciseScrollingDeltas && !flags.contains(.shift) ||
            flags.contains(.command) || flags.contains(.option) {
            let sensitivity: Double = event.hasPreciseScrollingDeltas ? 0.008 : 0.095
            let travel = max(-3, min(3, Double(y) * sensitivity))
            if travel != 0 {
                let point = position(event)
                perform?(event.hasPreciseScrollingDeltas ? .zoom(exp(travel), point) : .wheelZoom(exp(travel), point))
            }
        } else {
            let multiplier: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 36
            if flags.contains(.shift), abs(y) > abs(x) {
                perform?(.pan(CGSize(width: y * multiplier, height: 0)))
            } else {
                perform?(.pan(CGSize(width: x * multiplier, height: y * multiplier)))
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = position(event)
        down = point
        previous = point
        dragging = false
        drop = nil
        source = plot?.mode == .worldTree ? plot?.hit(point)?.item : nil
    }

    override func mouseDragged(with event: NSEvent) {
        guard let down else { return }
        let point = position(event)
        if !dragging && hypot(point.x - down.x, point.y - down.y) < 4 { return }
        dragging = true
        if let source {
            let candidate = plot?.hit(point)?.item
            drop = candidate?.kind == "folder" && candidate?.id != source.id ? candidate?.ref : nil
            if drop != nil { NSCursor.closedHand.set() } else { NSCursor.openHand.set() }
        } else {
            NSCursor.closedHand.set()
            perform?(.pan(CGSize(width: point.x - previous.x, height: point.y - previous.y)))
        }
        previous = point
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            down = nil
            source = nil
            dragging = false
            drop = nil
            NSCursor.arrow.set()
            needsDisplay = true
        }
        if dragging {
            if let source, let drop { perform?(.moveTo(source.ref, drop)) }
            return
        }
        guard let hit = plot?.hit(position(event)) else {
            perform?(event.clickCount > 1 ? .fit : .clear)
            return
        }
        if hit.disclosure {
            if event.clickCount == 1 { perform?(.fold(hit.item.id)) }
        } else if event.clickCount > 1 { perform?(.open(hit.item.ref)) }
        else {
            let extend = event.modifierFlags.contains(.command) || event.modifierFlags.contains(.shift)
            perform?(.select(hit.item.ref, extending: extend))
        }
    }

    func hint(for item: AtlasItem) -> String {
        guard let plot else { return item.title }
        if let node = plot.time?.nodes.first(where: { $0.id == item.id }) {
            let date = AtlasDates.label(node.timestamp, template: "!yyyy-MM-dd HH:mm:ss.SSS zzz")
            let basis = node.usesRecordedFallback ? tr("Recorded time") + " · " : ""
            return item.title + "\n" + basis + date
        }
        guard let node = plot.layout.node(item.id) else { return item.title }
        var details = [item.title]
        var parent = node.parent
        while let ancestor = parent, details.count < 6 {
            let next = plot.layout.nodes[ancestor]
            details.append(next.item?.title ?? plot.title)
            parent = next.parent
        }
        if parent != nil { details.append("…") }
        let path = details.reversed().joined(separator: " › ")
        guard item.kind == "folder" else { return path }
        return path + "\n" + fmt("%lld items", node.descendants)
    }

    override func mouseMoved(with event: NSEvent) {
        let match = plot?.hit(position(event))
        if hovered != match?.item.id {
            hovered = match?.item.id
            toolTip = match.map { hint(for: $0.item) }
            needsDisplay = true
        }
        if match != nil { NSCursor.pointingHand.set() } else { NSCursor.openHand.set() }
    }

    override func mouseExited(with event: NSEvent) {
        hovered = nil
        toolTip = nil
        NSCursor.arrow.set()
        needsDisplay = true
    }

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.contains(.command) { super.keyDown(with: event); return }
        switch event.keyCode {
        case 123, 126: perform?(.next(-1))
        case 124, 125: perform?(.next(1))
        case 36, 76:
            if plot?.selected.count == 1, let ref = plot?.primary { perform?(.open(ref)) }
        case 49:
            if plot?.selected.count == 1, let ref = plot?.primary { perform?(.collect(ref)) }
        case 53:
            if dragging { source = nil; down = nil; drop = nil; needsDisplay = true }
            else { perform?(.clear) }
        default: super.keyDown(with: event)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let plot else { return nil }
        let menu = NSMenu()
        func add(_ title: String, _ action: AtlasAction) {
            let item = NSMenuItem(title: title, action: #selector(activateMenu(_:)), keyEquivalent: "")
            item.representedObject = action
            item.target = self
            menu.addItem(item)
        }
        if let hit = plot.hit(position(event)) {
            let id = hit.item.id
            if hit.item.kind == "folder" && plot.mode == .worldTree {
                add(tr("Focus Branch"), .focus(id))
                if let node = plot.layout.node(id), node.descendants > 0, node.parent != nil {
                    add(node.folded ? tr("Expand Branch") : tr("Collapse Branch"), .fold(id))
                }
                add(tr("New Note Here…"), .newNote(hit.item.ref))
                add(tr("New Folder…"), .newFolder(hit.item.ref))
                add(tr("Import Here…"), .importInto(hit.item.ref))
                add(tr("Rename Folder…"), .rename(hit.item.ref))
            } else { add(tr("Open"), .open(hit.item.ref)) }
            add(plot.mode == .worldTree ? tr("Locate in Super Timeline") : tr("Locate in World Tree"), .crossReference(hit.item.ref))
            add(tr("Add to Selection"), .collect(hit.item.ref))
            add(tr("Move to Folder…"), .move(hit.item.ref))
            menu.addItem(.separator())
        } else if plot.mode == .worldTree {
            add(tr("New Note Here…"), .newNote(plot.layout.nodes.first?.item?.ref))
            add(tr("New Folder…"), .newFolder(plot.layout.nodes.first?.item?.ref))
        }
        if let frame = plot.time, !plot.usesRecordedTime {
            let point = position(event)
            let stamp = frame.node(at: point)?.timestamp ?? frame.time(atY: point.y)
            if ChronologyRuler.civilRange.contains(stamp) {
                add(tr("New Event at This Time…"), .newEvent(stamp))
                menu.addItem(.separator())
            }
        }
        add(tr("Fit to Window"), .fit)
        add(tr("Show as List"), .toggleList)
        return menu
    }

    @objc private func activateMenu(_ sender: NSMenuItem) {
        if let action = sender.representedObject as? AtlasAction { perform?(action) }
    }
}
