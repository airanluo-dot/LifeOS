import LifeCore
import SwiftUI

struct AtlasHeader: View {
    @Bindable var workspace: Workspace
    let session: OpenLibrary
    @Bindable var model: AtlasModel

    private var mode: Destination { workspace.context.browsing }
    private var isTree: Bool { mode == .worldTree }
    private var isList: Bool { model.isList(mode) }

    var body: some View {
        HStack(spacing: 12) {
            if isTree, let scope = model.state.scope, let root = model.catalog?.world.item(scope) {
                Button { model.handle(.root, workspace: workspace) } label: {
                    Label(tr("Entire Tree"), systemImage: "arrow.uturn.backward")
                }.accessibilityIdentifier("atlas.root")
                Text(verbatim: root.title).font(.headline).lineLimit(1)
            } else {
                Text(mode.title).font(.title3.weight(.semibold)).lineLimit(1)
                if let catalog = model.catalog {
                    let count = isTree ? catalog.world.items.count : catalog.axis(for: model.state).items.count
                    Text(fmt("%lld items", count)).font(.callout).foregroundStyle(.secondary)
                        .lineLimit(1).layoutPriority(-2)
                }
            }
            Spacer(minLength: 0)
            if isTree {
                Button {
                    workspace.requestFolder(under: model.catalog?.world.item(model.state.scope)?.ref)
                } label: {
                    Label(tr("New Folder…"), systemImage: "folder.badge.plus")
                }
                .labelStyle(.iconOnly)
                .help(tr("New Folder…")).accessibilityIdentifier("atlas.newFolder")
                Menu {
                    Button(tr("Expand All")) {
                        model.state.collapsed.removeAll()
                        model.handle(.root, workspace: workspace)
                    }
                    Button(tr("Collapse All")) {
                        guard let world = model.catalog?.world else { return }
                        model.state.collapsed = Set(world.items.filter { $0.kind == "folder" }.map(\.id))
                        model.handle(.root, workspace: workspace)
                    }
                    Divider()
                    Button(tr("Import Here…")) {
                        workspace.chooseImport(under: model.catalog?.world.item(model.state.scope)?.ref)
                    }
                } label: { Label(tr("Branches"), systemImage: "point.3.connected.trianglepath.dotted") }
                    .labelStyle(.iconOnly).fixedSize().help(tr("Branches"))
            } else {
                Menu {
                    Button {
                        model.state.recorded = false
                        model.state.timeline.fit()
                    } label: {
                        Label(tr("Event time"), systemImage: model.state.recorded ? "calendar" : "checkmark")
                    }
                    Button {
                        model.state.recorded = true
                        model.state.timeline.fit()
                    } label: {
                        Label(tr("Recorded time"), systemImage: model.state.recorded ? "checkmark" : "clock")
                    }
                    Divider()
                    Toggle(tr("Include Folders"), isOn: $model.state.showFoldersInTime)
                        .onChange(of: model.state.showFoldersInTime) { model.state.timeline.fit() }
                } label: {
                    Label(model.state.recorded ? tr("Recorded time") : tr("Event time"),
                          systemImage: model.state.recorded ? "clock" : "calendar")
                }
                .fixedSize().accessibilityIdentifier("atlas.timeBasis")
                .help(tr("A clock marks items ordered by recorded time when the event date is missing."))
                Button { model.handle(.reverse, workspace: workspace) } label: {
                    Image(systemName: model.state.timeline.reversed ? "arrow.up" : "arrow.down")
                }
                .accessibilityLabel(model.state.timeline.reversed ? tr("Newest First") : tr("Oldest First"))
                .accessibilityValue(model.state.timeline.reversed ? tr("Newest First") : tr("Oldest First"))
                .accessibilityIdentifier("atlas.reverse")
                .help(model.state.timeline.reversed ? tr("Newest First") : tr("Oldest First"))
            }
            Divider().frame(height: 17)
            Button {
                model.indexQuery = ""
                model.showIndex = true
            } label: { Label(tr("Locate an Item"), systemImage: "scope") }
                .accessibilityIdentifier("atlas.index")
                .labelStyle(.iconOnly)
                .help(tr("Locate an Item"))
                .popover(isPresented: $model.showIndex, arrowEdge: .bottom) {
                    AtlasIndex(workspace: workspace, model: model, mode: mode, compact: true)
                        .frame(width: 340, height: 375)
                }
            Button { model.handle(.toggleList, workspace: workspace) } label: {
                Label(isList ? tr("Show Diagram") : tr("Show as List"), systemImage: isList ? mode.symbol : "list.bullet")
            }
            .labelStyle(.iconOnly)
            .accessibilityIdentifier("atlas.list")
            .help(isList ? tr("Show Diagram") : tr("Show as List"))
        }
        .padding(.horizontal, 16)
        .frame(height: 49)
        .controlSize(.regular)
    }
}

struct AtlasFooter: View {
    @Bindable var workspace: Workspace
    let session: OpenLibrary
    @Bindable var model: AtlasModel

    private var mode: Destination { workspace.context.browsing }
    private var isTree: Bool { mode == .worldTree }
    private var selected: AtlasItem? { model.visibleSelection(mode) }
    private var label: String { model.zoomLabel(mode) }

    var body: some View {
        HStack(spacing: 8) {
            if let selected {
                actions(selected)
            } else {
                Label(tr("Drag to pan · Pinch to zoom"), systemImage: "hand.draw")
                    .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    .layoutPriority(-2)
            }
            Spacer(minLength: 0)
            if !model.isList(mode) { zoomControls }
        }
        .controlSize(.small)
        .padding(.horizontal, 14)
        .frame(height: 45)
    }

    @ViewBuilder private func actions(_ item: AtlasItem) -> some View {
        let many = workspace.context.listSelection.count > 1
        if !many {
            Text(verbatim: item.title).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: 175, alignment: .leading).layoutPriority(-1)
        }
        if isTree, item.kind == "folder", !many {
            if item.id != model.state.scope {
                let folded = model.state.collapsed.contains(item.id)
                Button { model.handle(.fold(item.id), workspace: workspace) } label: {
                    Image(systemName: folded ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left")
                }
                .accessibilityLabel(folded ? tr("Expand Branch") : tr("Collapse Branch"))
                .accessibilityValue(folded ? tr("Collapsed") : tr("Expanded"))
                .help(folded ? tr("Expand Branch") : tr("Collapse Branch"))
                .accessibilityIdentifier("atlas.fold")
                .disabled((model.catalog?.world.descendants[item.id] ?? 0) == 0)
                Button { model.handle(.focus(item.id), workspace: workspace) } label: {
                    Label(tr("Focus Branch"), systemImage: "viewfinder")
                }.labelStyle(.iconOnly).help(tr("Focus Branch")).accessibilityIdentifier("atlas.focusBranch")
            }
        }
        if !many {
            Button {
                workspace.context.atlas = model.state
                workspace.openAtlasItem(item.ref)
            } label: { Label(tr("Open"), systemImage: "arrow.up.right.square") }
                .labelStyle(.iconOnly).help(tr("Open"))
                .accessibilityIdentifier("atlas.selected.open")
        }
        Button {
            if many { workspace.collect(workspace.activeSelection) }
            else { model.handle(.collect(item.id), workspace: workspace) }
        } label: {
            if many { Text(fmt("Collect %lld items", workspace.context.listSelection.count)) }
            else { Label(tr("Add to Selection"), systemImage: "rectangle.stack.badge.plus").labelStyle(.iconOnly) }
        }
        .disabled(!many && workspace.selection.contains(item.ref))
        .help(tr("Add to Selection")).accessibilityIdentifier("atlas.selected.collect")
        Menu {
            if !many && item.kind == "folder" {
                Button(tr("New Folder…")) { model.handle(.newFolder(item.id), workspace: workspace) }
                Button(tr("Import Here…")) { model.handle(.importInto(item.id), workspace: workspace) }
                Button(tr("Rename Folder…")) { model.handle(.rename(item.id), workspace: workspace) }
                Divider()
            }
            Button(tr("Move to Folder…")) {
                workspace.prompt = Prompt(.organize(.move(many ? workspace.activeSelection : [item.ref])))
            }
            Button(tr("New Folder with Selection…")) {
                workspace.requestFolder(grouping: many ? workspace.activeSelection : [item.ref])
            }
            if !many {
                Divider()
                Button(tr("Center on Item")) { model.handle(.reveal(item.id), workspace: workspace) }
                Button(tr("Copy Fixed Link")) { workspace.copy(item.ref) }
                Button(tr("Bookmark…")) {
                    workspace.prompt = Prompt(.save(Capture(.bookmark, from: workspace.context, at: item.ref)))
                }
            }
        } label: {
            Label(tr("Organize"), systemImage: "ellipsis.circle")
        }.labelStyle(.iconOnly).fixedSize()
    }

    @ViewBuilder private var zoomControls: some View {
        Button { model.handle(.zoomOut, workspace: workspace) } label: {
            Label(tr("Zoom Out"), systemImage: "minus")
        }
        .disabled(!isTree && model.state.timeline.zoom <= 0)
        .accessibilityIdentifier("atlas.zoomOut").help(tr("Zoom Out")).labelStyle(.iconOnly)
        Slider(value: Binding(
            get: { model.sliderPosition(mode) },
            set: { model.setSlider($0, workspace: workspace) }
        ), in: 0...1)
            .accessibilityLabel(tr("Magnification"))
            .accessibilityIdentifier("atlas.zoomSlider")
            .frame(minWidth: 40, idealWidth: 112, maxWidth: 148)
            .help(tr("Magnification"))
        Button { model.handle(.zoomIn, workspace: workspace) } label: {
            Label(tr("Zoom In"), systemImage: "plus")
        }
        .accessibilityIdentifier("atlas.zoomIn").help(tr("Zoom In")).labelStyle(.iconOnly)
        Text(verbatim: label).monospacedDigit().font(.callout)
            .lineLimit(1).minimumScaleFactor(0.7)
            .frame(width: 64)
            .accessibilityValue(label).accessibilityIdentifier("atlas.zoomValue")
        Button { model.handle(.fit, workspace: workspace) } label: {
            Label(tr("Fit to Window"), systemImage: "arrow.down.right.and.arrow.up.left")
        }
        .labelStyle(.iconOnly).accessibilityIdentifier("atlas.fit").help(tr("Fit to Window"))
    }
}

struct AtlasIndex: View {
    let workspace: Workspace
    @Bindable var model: AtlasModel
    let mode: Destination
    let compact: Bool
    @State private var query = ""

    private var items: [AtlasItem] {
        let all: [AtlasItem]
        if compact, let catalog = model.catalog {
            all = catalog.world.items.filter { mode == .worldTree || model.state.showFoldersInTime || $0.kind != "folder" }
        } else { all = model.items(for: mode) }
        guard !query.isEmpty else { return all }
        return all.filter { $0.title.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        VStack(spacing: 0) {
            TextField(tr("Filter by title"), text: $query)
                .textFieldStyle(.roundedBorder).padding(10)
            Divider()
            List(items) { item in
                HStack(spacing: 10) {
                    Button {
                        model.handle(.reveal(item.id), workspace: workspace)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: Kind.symbol(item.kind))
                                .foregroundStyle(.tint).frame(width: 20)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: item.title).font(.body).lineLimit(1)
                                subtitle(item).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            Spacer()
                            Image(systemName: "scope").foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 3)
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    .accessibilityIdentifier("atlas.jump.\(item.kind)")
                    .accessibilityHint(tr("Center on Item"))
                    if !compact {
                        Button(tr("Open")) { workspace.openAtlasItem(item.ref) }
                        Button(tr("Add to Selection")) { workspace.collect([item.ref]) }
                            .disabled(workspace.selection.contains(item.ref))
                    }
                }
            }
            .listStyle(.inset)
            .overlay { if items.isEmpty { ContentUnavailableView.search(text: query) } }
        }
    }

    private func subtitle(_ item: AtlasItem) -> Text {
        guard let catalog = model.catalog else { return Text("") }
        if mode == .worldTree {
            let trail = catalog.world.ancestors(of: item.id).suffix(3).map(\.title)
            return Text(verbatim: trail.isEmpty ? Kind.name(item.kind) : trail.joined(separator: " › "))
        }
        let axis = catalog.axis(for: model.state)
        let prefix = !axis.recorded && item.occurredMS == nil ? tr("Recorded time") + " · " : ""
        return Text(verbatim: prefix + axis.timestamp(of: item).instant.formatted(date: .abbreviated, time: .standard))
    }
}
