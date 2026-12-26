import AppKit
import LifeCore

/// Each visible, legible card is an actual accessibility button, independent of
/// AppKit's drawing primitives. The native list remains available at every scale.
private final class AtlasCardElement: NSAccessibilityElement, NSAccessibilityButton {
    var identifierText = ""
    var titleText = ""
    var readFrame: () -> NSRect = { .zero }
    var press: () -> Bool = { false }

    // NSAccessibilityButton inherits a nonoptional identifier requirement,
    // while NSAccessibilityElement's general getter returns String?.
    override func accessibilityIdentifier() -> String { identifierText }
    override func accessibilityLabel() -> String? { titleText }
    override func accessibilityFrame() -> NSRect { readFrame() }
    override func accessibilityPerformPress() -> Bool { press() }
}

@MainActor
final class AtlasAccessibility {
    private var elements = [Reference: AtlasCardElement]()

    private var cached: [AtlasCardElement]?

    func invalidate() { cached = nil }

    func removeChildren() {
        invalidate()
        for child in elements.values {
            child.setAccessibilityCustomActions(nil)
            child.setAccessibilityParent(nil)
            child.readFrame = { .zero }
            child.press = { false }
        }
        elements.removeAll()
    }

    /// AppKit asks on demand. Retain identity while a card stays visible so that
    /// scrolling or changing magnification does not continually reset VoiceOver.
    func children(in view: AtlasDocumentView, plot: AtlasPlot) -> [Any] {
        if let cached { return cached }
        let area = CGRect(origin: .zero, size: plot.size)
        let cards: [(AtlasItem, CGRect)]
        if let frame = plot.time {
            cards = frame.nodes.map { ($0.item, $0.rect) }
        } else {
            let camera = plot.camera, layout = plot.layout
            let scale = camera.scale(in: plot.size, for: layout)
            let points = scale < WorldTree.Layout.pointScale
            let indices = points ? plot.selected.compactMap { layout.lookup[$0] } :
                layout.visible(in: camera.rect(in: plot.size, on: layout), scale: scale)
            cards = indices.sorted().compactMap { i in
                let node = layout.nodes[i]
                guard let item = node.item else { return nil }
                let p = camera.screen(node.center, in: plot.size, on: layout)
                let w = points ? 12 : node.width * scale
                let h = points ? 12 : node.height * scale
                return (item, CGRect(x: p.x - w / 2, y: p.y - h / 2, width: w, height: h))
            }
        }

        var next = [Reference: AtlasCardElement]()
        var children = [AtlasCardElement]()
        for (item, frame) in cards {
            let visible = frame.intersection(area)
            guard !visible.isNull, visible.width >= 1, visible.height >= 1 else { continue }
            let ref = item.ref
            let child = elements[ref] ?? AtlasCardElement()
            child.setAccessibilityParent(view)
            child.setAccessibilityElement(true)
            child.setAccessibilityRole(.button)
            child.identifierText = "atlas.card.\(item.kind).\(item.id.uuidString)"
            child.titleText = item.title
            child.setAccessibilitySelected(plot.selected.contains(item.id))
            child.setAccessibilityValue(Kind.name(item.kind))
            child.setAccessibilityHelp(view.hint(for: item))
            child.setAccessibilityFrameInParentSpace(visible)
            // The drawing is flipped. Resolve to the current screen on every request,
            // including after a window has moved to a different screen.
            child.readFrame = { [weak view] in
                guard let view, let window = view.window else { return .zero }
                return window.convertToScreen(view.convert(visible, to: nil))
            }
            child.press = { [weak view] in
                guard let perform = view?.perform else { return false }
                perform(.open(ref))
                return true
            }
            var actions = [NSAccessibilityCustomAction]()
            if !plot.collected.contains(ref) {
                actions.append(NSAccessibilityCustomAction(name: tr("Add to Selection")) { [weak view] in
                    guard let perform = view?.perform else { return false }
                    perform(.collect(ref))
                    return true
                })
            }
            actions.append(NSAccessibilityCustomAction(name: tr("Center on Item")) { [weak view] in
                guard let perform = view?.perform else { return false }
                perform(.locate(ref))
                return true
            })
            child.setAccessibilityCustomActions(actions)
            next[ref] = child
            children.append(child)
        }
        for (ref, child) in elements where next[ref] == nil {
            child.press = { false }
            child.readFrame = { .zero }
            child.setAccessibilityCustomActions(nil)
            child.setAccessibilityParent(nil)
        }
        elements = next
        cached = children
        return children
    }
}
