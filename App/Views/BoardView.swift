import AppKit
import LifeCore
import SwiftUI

struct BoardView: View {
    @Bindable var workspace: Workspace
    let record: Record
    let editable: Bool
    @State private var layout: BoardLayout?
    @State private var selection: Set<UUID> = []
    @State private var drawing: CGRect?
    @State private var movement = CGSize.zero
    @State private var viewport = CGRect(x: 0, y: 0, width: 950, height: 600)
    @State private var zoom = 1.0
    @State private var issue: String?
    @State private var listMode = false
    @State private var undoStack: [BoardLayout] = []
    @State private var redoStack: [BoardLayout] = []

    private var dirty: Bool { workspace.context.boardDrafts[record.ref] != nil }
    private var selected: [Reference] {
        layout?.nodes.filter { selection.contains($0.id) }.map(\.ref) ?? []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let issue { InlineIssue(text: issue) }
            if let layout {
                controls
                if !listMode { surface(layout) } else { list(layout) }
                if dirty {
                    HStack {
                        Label(tr("Unsaved layout"), systemImage: "pencil")
                            .font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Button(tr("Discard Layout Changes")) { discardChanges() }
                        Button(tr("Save Board")) { save(layout) }.disabled(!editable || workspace.busy)
                    }.controlSize(.small)
                }
            }
        }
        .task(id: record.ref) {
            do {
                layout = try workspace.context.boardDrafts[record.ref] ?? BoardLayout(record: record)
                zoom = workspace.context.navigation.current?.zoom ?? 1
            } catch { issue = userMessage(error) }
        }
    }

    private var controls: some View {
        VStack(spacing: 8) {
            HStack {
                Picker(tr("Board mode"), selection: $listMode) {
                    Text(tr("Board")).tag(false)
                    Text(tr("List")).tag(true)
                }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 140)
                Spacer()
                if editable {
                    Button(tr("Place Selection")) { change { $0.add(workspace.selection) } }
                        .disabled(workspace.selection.isEmpty)
                }
                Menu {
                    Button(tr("Add to Selection")) { workspace.collect(selected) }.disabled(selected.isEmpty)
                    Button(tr("Open")) {
                        if let ref = selected.first { workspace.open(ref, reason: tr("Board")) }
                    }.disabled(selected.count != 1)
                    Button(tr("Connect Items…")) {
                        if selected.count == 2 { workspace.prompt = Prompt(.relate(selected[0], selected[1])) }
                    }.disabled(selected.count != 2 || selected.first == selected.last)
                    if editable {
                        Divider()
                        Button(tr("Undo Layout")) { undo() }.disabled(undoStack.isEmpty)
                        Button(tr("Redo Layout")) { redo() }.disabled(redoStack.isEmpty)
                        Button(tr("Align Tops")) { change { $0.align(selection, horizontally: true) } }
                            .disabled(selection.count < 2)
                        Button(tr("Align Left Edges")) { change { $0.align(selection, horizontally: false) } }
                            .disabled(selection.count < 2)
                        Button(tr("Group")) { change { $0.group(selection, together: true) } }
                            .disabled(selection.count < 2)
                        Button(tr("Ungroup")) { change { $0.group(selection, together: false) } }
                            .disabled(selection.isEmpty)
                        Button(tr("Remove from Board")) {
                            change { $0.remove(selection) }
                            selection = []
                        }.disabled(selection.isEmpty)
                    }
                } label: { Label(tr("Board Actions"), systemImage: "ellipsis.circle") }
                    .labelStyle(.iconOnly).fixedSize()
            }
            if !listMode {
                HStack {
                    Image(systemName: "minus.magnifyingglass")
                    Slider(value: $zoom, in: 0.4...2.5, step: 0.1)
                        .accessibilityLabel(tr("Zoom"))
                    Image(systemName: "plus.magnifyingglass")
                    Button(zoom.formatted(.percent.precision(.fractionLength(0)))) { zoom = 1 }
                }
                .onChange(of: zoom) { _, value in workspace.context.rememberPosition(zoom: value) }
            }
        }.controlSize(.small)
    }

    private func surface(_ board: BoardLayout) -> some View {
        let size = board.size
        return ScrollView([.horizontal, .vertical]) {
            ZStack(alignment: .topLeading) {
                Color(nsColor: .textBackgroundColor)
                    .contentShape(Rectangle())
                    .gesture(boxGesture(board))
                    .onTapGesture { selection = [] }
                ForEach(visible(board)) { node in
                    BoardTile(workspace: workspace, placement: node, active: selection.contains(node.id))
                        .position(x: node.rect.midX, y: node.rect.midY)
                        .offset(selection.contains(node.id) ? movement : .zero)
                        .onTapGesture { select(node.id, in: board) }
                        .gesture(moveGesture(node, board))
                        .contextMenu { ReferenceActions(workspace: workspace, ref: node.ref) }
                }
                if let drawing {
                    Rectangle().fill(Color.accentColor.opacity(0.12))
                        .overlay(Rectangle().stroke(Color.accentColor))
                        .frame(width: drawing.width, height: drawing.height)
                        .offset(x: drawing.minX, y: drawing.minY)
                        .allowsHitTesting(false)
                }
            }
            .frame(width: size.width, height: size.height)
            .coordinateSpace(name: "board")
            .scaleEffect(zoom, anchor: .topLeading)
            .frame(width: size.width * zoom, height: size.height * zoom, alignment: .topLeading)
        }
        .onScrollGeometryChange(for: CGRect.self, of: { $0.visibleRect }) { _, rect in viewport = rect }
        .frame(height: 345)
        .overlay(RoundedRectangle(cornerRadius: 5).stroke(.quaternary))
        .accessibilityHint(tr("Switch to List to select and arrange items using the keyboard."))
    }

    private func visible(_ board: BoardLayout) -> [BoardLayout.Placement] {
        let area = CGRect(x: viewport.minX / zoom, y: viewport.minY / zoom,
                          width: viewport.width / zoom, height: viewport.height / zoom)
            .insetBy(dx: -190, dy: -100)
        return board.nodes.filter { $0.rect.intersects(area) || (movement != .zero && selection.contains($0.id)) }
    }

    private func list(_ board: BoardLayout) -> some View {
        VStack(alignment: .leading) {
            List(board.nodes, selection: $selection) { node in
                ReferenceRow(workspace: workspace, ref: node.ref, reason: tr("Board"))
                    .tag(node.id)
            }.frame(height: 220)
            if editable {
                HStack {
                    Button { nudge(-10, 0) } label: { Label(tr("Move left"), systemImage: "arrow.left") }
                    Button { nudge(10, 0) } label: { Label(tr("Move right"), systemImage: "arrow.right") }
                    Button { nudge(0, -10) } label: { Label(tr("Move up"), systemImage: "arrow.up") }
                    Button { nudge(0, 10) } label: { Label(tr("Move down"), systemImage: "arrow.down") }
                }.labelStyle(.iconOnly).disabled(selection.isEmpty)
            }
        }
    }

    private func boxGesture(_ board: BoardLayout) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .named("board"))
            .onChanged { event in
                let area = CGRect(origin: event.startLocation, size: event.translation).standardized
                drawing = area
                selection = board.selection(intersecting: area)
            }
            .onEnded { _ in drawing = nil }
    }

    private func moveGesture(_ node: BoardLayout.Placement, _ board: BoardLayout) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named("board"))
            .onChanged { event in
                guard editable else { return }
                if !selection.contains(node.id) { selection = board.includingGroups([node.id]) }
                movement = event.translation
            }
            .onEnded { event in
                change { $0.move(selection, by: event.translation) }
                movement = .zero
            }
    }

    private func select(_ id: UUID, in board: BoardLayout) {
        let group = board.includingGroups([id])
        if NSEvent.modifierFlags.contains(.command) || NSEvent.modifierFlags.contains(.shift) {
            if selection.contains(id) { selection.subtract(group) } else { selection.formUnion(group) }
        } else { selection = group }
    }

    private func nudge(_ dx: Double, _ dy: Double) {
        change { $0.move(selection, by: CGSize(width: dx, height: dy)) }
    }

    private func change(_ operation: (inout BoardLayout) -> Void) {
        guard editable, let previous = layout else { return }
        var next = previous
        operation(&next)
        guard next != previous else { return }
        undoStack = Array((undoStack + [previous]).suffix(20))
        redoStack.removeAll()
        draft(next)
    }

    private func draft(_ next: BoardLayout) {
        layout = next
        workspace.context.boardDrafts[record.ref] = next
        selection.formIntersection(next.nodes.map(\.id))
    }

    private func undo() {
        guard let next = undoStack.popLast(), let layout else { return }
        redoStack.append(layout)
        draft(next)
    }

    private func redo() {
        guard let next = redoStack.popLast(), let layout else { return }
        undoStack.append(layout)
        draft(next)
    }

    private func discardChanges() {
        do {
            layout = try BoardLayout(record: record)
            workspace.context.boardDrafts[record.ref] = nil
            undoStack.removeAll()
            redoStack.removeAll()
            selection = []
        } catch { issue = userMessage(error) }
    }

    private func save(_ board: BoardLayout) {
        workspace.run(tr("Saving board…")) { workspace in
            let content = try board.updating(record)
            try await workspace.write(.revise(base: record.ref, content: content), reason: tr("Save Board"))
            workspace.context.boardDrafts[record.ref] = nil
        }
    }
}

private struct BoardTile: View {
    let workspace: Workspace
    let placement: BoardLayout.Placement
    let active: Bool
    @State private var label: ReferenceLabel?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(label?.title ?? tr("Loading…"), systemImage: label?.symbol ?? "link")
                .font(.callout.weight(.medium)).lineLimit(2)
            HStack {
                Text(label?.subtitle ?? "").lineLimit(1)
                if placement.group != nil { Image(systemName: "square.3.layers.3d") }
            }.font(.caption).foregroundStyle(.secondary)
        }
        .padding(10)
        .frame(width: BoardLayout.width, height: BoardLayout.height, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9)
            .stroke(active ? Color.accentColor : Color.secondary.opacity(0.55), lineWidth: active ? 3 : 1))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(active ? .isSelected : [])
        .task(id: placement.ref) { label = await workspace.label(for: placement.ref) }
    }
}
