import AppKit
import LifeAgent
import SwiftUI

/// Paths are drawn into a viewport-sized backing store even when imported
/// nodes are tens of thousands of points apart. Buttons remain native controls.
struct WorkflowEditorCanvas: View {
    @Binding var draft: WorkflowDraft
    let agents: [AgentDefinition]

    @State private var zoom = 1.0
    @State private var pinch: Double?
    @State private var viewport = CGRect(x: 0, y: 0, width: 760, height: 580)
    @State private var moving: UUID?
    @State private var delta = CGSize.zero
    @State private var wire: DragWire?

    private struct DragWire {
        let from: UUID
        let route: EdgeRoute
        let point: CGPoint
        let target: UUID?
    }

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { area in
                ScrollViewReader { reader in
                    ScrollView([.horizontal, .vertical]) {
                        let width = draft.size.width * zoom
                        let height = draft.size.height * zoom
                        // Keep wire hit-testing in unpadded graph coordinates.
                        // At overview scale, use the whole window to frame the graph.
                        let overview = zoom < 0.75 && width <= area.size.width + 0.5 && height <= area.size.height + 0.5
                        surface
                            .frame(width: max(overview ? 0 : area.size.width, width),
                                   height: max(overview ? 0 : area.size.height, height), alignment: .topLeading)
                            .coordinateSpace(name: "workflow.surface")
                            .frame(minWidth: area.size.width, minHeight: area.size.height, alignment: .center)
                            .background(Color(nsColor: .textBackgroundColor).onTapGesture { draft.selection = nil })
                    }
                    .onScrollGeometryChange(for: CGRect.self, of: { $0.visibleRect }) { _, next in viewport = next }
                    .onChange(of: draft.selection) { _, _ in
                        if let node = draft.selectedNode,
                           !viewport.contains(CGPoint(x: rect(node).midX * zoom, y: rect(node).midY * zoom)) {
                            reader.scrollTo(node.id, anchor: .center)
                        }
                    }
                    .simultaneousGesture(magnify)
                    .accessibilityHint(tr("Switch to List to edit steps and connections with the keyboard."))
                    .accessibilityIdentifier("workflow.canvas")
                }
            }
            Divider()
            controls
        }
    }

    private var fit: Double {
        min(1, max(0.001, min(viewport.width / draft.size.width, viewport.height / draft.size.height)))
    }

    private var controls: some View {
        HStack(spacing: 8) {
            Button { zoom = max(min(fit, 0.25), zoom / 1.25) } label: {
                Label(tr("Zoom Out"), systemImage: "minus.magnifyingglass")
            }
            .labelStyle(.iconOnly).help(tr("Zoom Out"))
            Slider(value: $zoom, in: min(0.25, fit)...2)
                .accessibilityLabel(tr("Zoom")).accessibilityIdentifier("workflow.zoom")
            Button { zoom = min(2, zoom * 1.25) } label: {
                Label(tr("Zoom In"), systemImage: "plus.magnifyingglass")
            }
            .labelStyle(.iconOnly).help(tr("Zoom In"))
            Button(zoom.formatted(.percent.precision(.fractionLength(0)))) { zoom = 1 }
                .monospacedDigit().help(tr("Actual Size"))
            Button(tr("Fit")) { zoom = fit }
                .accessibilityIdentifier("workflow.fit")
        }
        .controlSize(.small).padding(.horizontal, 12).padding(.vertical, 9)
    }

    private var magnify: some Gesture {
        MagnifyGesture()
            .onChanged { event in
                let initial = pinch ?? zoom
                pinch = initial
                zoom = min(2, max(min(fit, 0.25), initial * event.magnification))
            }
            .onEnded { _ in pinch = nil }
    }

    private var surface: some View {
        let links = paths
        // A little overscan keeps the connection layer visible as scrolling begins.
        let area = viewport.insetBy(dx: -64, dy: -64)
        return ZStack(alignment: .topLeading) {
            Color(nsColor: .textBackgroundColor)
                .contentShape(Rectangle()).onTapGesture { draft.selection = nil }
            Canvas { context, _ in
                context.translateBy(x: -area.minX, y: -area.minY)
                context.scaleBy(x: zoom, y: zoom)
                for link in links { link.draw(in: &context, zoom: zoom) }
            }
            .frame(width: area.width, height: area.height)
            .offset(x: area.minX, y: area.minY)
            .allowsHitTesting(false).accessibilityHidden(true)
            if zoom >= 0.5 {
                ForEach(links) { link in
                    if let selection = link.selection, !link.label.isEmpty {
                        Button { draft.selection = selection } label: {
                            Text(verbatim: link.label)
                                .font(.caption2.weight(.medium))
                                .lineLimit(2).multilineTextAlignment(.center)
                                .frame(maxWidth: 88).padding(.vertical, 3).padding(.horizontal, 5)
                                .background(.background, in: RoundedRectangle(cornerRadius: 6))
                                .overlay(RoundedRectangle(cornerRadius: 6)
                                    .stroke(link.selected ? Color.accentColor : .secondary.opacity(0.35)))
                        }
                        .buttonStyle(.plain)
                        .help(link.label).accessibilityLabel(link.accessibility)
                        .scaleEffect(zoom)
                        .position(x: link.middle.x * zoom, y: link.middle.y * zoom)
                    }
                }
            }
            ForEach(draft.value.nodes) { node in
                let bounds = rect(node)
                tile(node)
                    .scaleEffect(zoom)
                    .position(x: bounds.midX * zoom, y: bounds.midY * zoom)
                    .id(node.id)
                    .zIndex(moving == node.id ? 2 : 1)
            }
        }
    }

    private func tile(_ node: WorkflowNode) -> some View {
        let active = draft.selection == .node(node.id)
        let highlighted = active || wire?.target == node.id
        return Button { draft.selection = .node(node.id) } label: {
            Group {
                if zoom < 0.23 {
                    Image(systemName: node.kind.editorSymbol)
                        .font(.system(size: 50, weight: .medium))
                        .frame(maxWidth: .infinity)
                } else if zoom < 0.72 {
                    // Avoid shrinking a three-line inspector summary into
                    // unreadable microtext when fitting a long dependency tree.
                    HStack(spacing: 6) {
                        if zoom > 0.4 {
                            Image(systemName: node.kind.editorSymbol)
                                .font(.system(size: 12 / zoom, weight: .medium))
                                .foregroundStyle(.tint)
                        }
                        Text(verbatim: draft.displayName(node))
                            .font(.system(size: min(36, 11 / zoom), weight: .semibold))
                            .lineLimit(2).multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 5) {
                            Label(node.kind.editorTitle, systemImage: node.kind.editorSymbol)
                                .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                            if node.parentID != nil { Image(systemName: "arrow.turn.down.right").font(.caption) }
                        }
                        Text(verbatim: draft.displayName(node)).font(.headline).lineLimit(1)
                        Text(verbatim: node.editorSummary(agents))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
            }
            .padding(.horizontal, zoom < 0.4 ? 20 : 17)
            .frame(width: WorkflowDraft.width, height: WorkflowDraft.height, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12)
                .stroke(highlighted ? Color.accentColor : .secondary.opacity(0.55),
                        lineWidth: (highlighted ? 2.5 : 1) / min(1, max(zoom, 0.3))))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(fmt("%@ · %@", node.kind.editorTitle, draft.displayName(node)))
        .help(draft.displayName(node) + " · " + node.editorSummary(agents))
        .accessibilityValue(node.editorSummary(agents))
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier("workflow.tile." + node.kind.rawValue)
        .simultaneousGesture(move(node))
        .overlay(alignment: .leading) {
            Circle().fill(.background).overlay(Circle().stroke(.secondary, lineWidth: 1.5))
                .frame(width: 10, height: 10).offset(x: -5).allowsHitTesting(false)
        }
        .overlay(alignment: .trailing) {
            if node.kind == .condition {
                VStack(spacing: 10) {
                    port(node, route: .whenTrue, symbol: "checkmark.circle.fill")
                    port(node, route: .whenFalse, symbol: "xmark.circle.fill")
                }.offset(x: 5)
            } else {
                port(node, route: .always, symbol: "arrow.right.circle.fill").offset(x: 5)
            }
        }
    }

    private func port(_ source: WorkflowNode, route: EdgeRoute, symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 17, weight: .medium)).foregroundStyle(.tint)
            .frame(width: 24, height: 24)
            .background(.background, in: Circle()).contentShape(Circle())
            .help(route == .always ? tr("Drag to connect a step") : route.editorTitle)
            .gesture(connect(source, route: route))
            .accessibilityHidden(true)
    }

    private func rect(_ node: WorkflowNode) -> CGRect {
        WorkflowDraft.rect(node, offset: moving == node.id ? delta : .zero)
    }

    private func move(_ node: WorkflowNode) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named("workflow.surface"))
            .onChanged { event in
                guard wire == nil else { return }
                moving = node.id
                delta = CGSize(width: event.translation.width / zoom, height: event.translation.height / zoom)
            }
            .onEnded { _ in
                if moving == node.id { draft.move(node.id, by: delta) }
                delta = .zero
                moving = nil
            }
    }

    private func connect(_ source: WorkflowNode, route: EdgeRoute) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .named("workflow.surface"))
            .onChanged { event in
                let point = CGPoint(x: event.location.x / zoom, y: event.location.y / zoom)
                wire = DragWire(from: source.id, route: route, point: point,
                                target: draft.destination(at: point, from: source.id)?.id)
            }
            .onEnded { event in
                defer { wire = nil }
                let point = CGPoint(x: event.location.x / zoom, y: event.location.y / zoom)
                if let target = draft.destination(at: point, from: source.id) {
                    draft.connect(from: source.id, to: target.id, route: route)
                }
            }
    }

    private func output(_ node: WorkflowNode, _ route: EdgeRoute) -> CGPoint {
        let frame = rect(node)
        let offset: Double = route == .whenTrue ? -17 : route == .whenFalse ? 17 : 0
        return CGPoint(x: frame.maxX, y: frame.midY + offset)
    }

    private var paths: [WorkflowPath] {
        var paths = [WorkflowPath]()
        for edge in draft.value.edges {
            guard let from = draft.node(edge.from), let to = draft.node(edge.to) else { continue }
            let end = rect(to)
            paths.append(WorkflowPath(key: edge.id, start: output(from, edge.route),
                                      end: CGPoint(x: end.minX - 6, y: end.midY),
                                      selection: .edge(edge.id), selected: draft.selection == .edge(edge.id),
                                      label: edge.editorLabel,
                                      accessibility: fmt("%@ → %@", draft.displayName(from), draft.displayName(to)) + " · " + edge.editorLabel))
        }
        for node in draft.value.nodes where node.kind == .loop {
            guard let entry = node.loopStart, let target = draft.node(entry) else { continue }
            let a = rect(node), b = rect(target)
            paths.append(WorkflowPath(key: node.id, start: CGPoint(x: a.midX, y: a.maxY),
                                      end: CGPoint(x: b.midX, y: b.maxY + 2),
                                      selection: .node(node.id), selected: draft.selection == .node(node.id),
                                      label: "↶ ×\(node.iterations)", accessibility: fmt("Repeat from %@", draft.displayName(target)),
                                      loop: true))
        }
        if let wire, let source = draft.node(wire.from) {
            paths.append(WorkflowPath(key: wire.from, start: output(source, wire.route),
                                      end: wire.point, selection: nil, selected: true,
                                      label: "", accessibility: ""))
        }
        return paths
    }
}

private struct WorkflowPath: Identifiable, Sendable {
    let key: UUID
    var id: String { (selection == nil ? "preview" : loop ? "loop" : "edge") + key.uuidString }
    let start: CGPoint
    let end: CGPoint
    let selection: WorkflowDraft.Selection?
    let selected: Bool
    let label: String
    let accessibility: String
    var loop = false

    private var handles: (CGPoint, CGPoint) {
        if loop {
            let y = max(start.y, end.y) + 60
            return (CGPoint(x: start.x, y: y), CGPoint(x: end.x, y: y))
        }
        if end.x - start.x < 20 {
            let y = max(start.y, end.y) + 115
            return (CGPoint(x: start.x + 95, y: y), CGPoint(x: end.x - 95, y: y))
        }
        let bend = min(220, max(25, (end.x - start.x) * 0.5))
        return (CGPoint(x: start.x + bend, y: start.y), CGPoint(x: end.x - bend, y: end.y))
    }

    var middle: CGPoint {
        let (a, b) = handles
        return CGPoint(x: (start.x + 3 * a.x + 3 * b.x + end.x) / 8,
                       y: (start.y + 3 * a.y + 3 * b.y + end.y) / 8)
    }

    func draw(in context: inout GraphicsContext, zoom: Double) {
        let (a, b) = handles
        let color: Color = selected ? .accentColor : .secondary
        var line = Path()
        line.move(to: start)
        line.addCurve(to: end, control1: a, control2: b)
        context.stroke(line, with: .color(color),
                       style: StrokeStyle(lineWidth: max(selected ? 2.5 : 1.5, 1 / zoom), lineCap: .round,
                                          dash: loop || selection == nil ? [5, 4] : []))
        let angle = atan2(end.y - b.y, end.x - b.x)
        var arrow = Path()
        arrow.move(to: end)
        for offset in [-0.48, 0.48] {
            arrow.addLine(to: CGPoint(x: end.x - 9 * cos(angle + offset), y: end.y - 9 * sin(angle + offset)))
        }
        arrow.closeSubpath()
        context.fill(arrow, with: .color(color))
    }
}
