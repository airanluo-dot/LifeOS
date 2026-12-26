import LifeCore
import SwiftUI

struct AtlasHeader: View {
    @Bindable var workspace: Workspace
    let session: OpenLibrary
    @Bindable var model: AtlasModel
    let time: ChronologyFrame?

    private var mode: Destination { workspace.context.browsing }
    private var isTree: Bool { mode == .worldTree }
    private var isList: Bool { model.isList(mode) }

    var body: some View {
        HStack(spacing: model.size.width < 520 ? 6 : 12) {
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
                    .accessibilityIdentifier("atlas.branches")
            } else {
                if let time, let catalog = model.catalog, !time.folds.isEmpty {
                    let axis = catalog.axis(for: model.state)
                    HStack(spacing: 5) {
                        if time.hiddenLeft > 0 { lateral(time, axis: axis, onLeft: true) }
                        if time.hiddenRight > 0 { lateral(time, axis: axis, onLeft: false) }
                    }
                    .controlSize(.small)
                    .fixedSize()
                }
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
                    Toggle(tr("Include Folders"), isOn: Binding(
                        get: { model.state.showFoldersInTime },
                        set: { model.state.showFoldersInTime = $0; model.state.timeline.fit() }
                    ))
                } label: {
                    if model.size.width < 480 {
                        Image(systemName: model.state.recorded ? "clock" : "calendar")
                            .accessibilityLabel(model.state.recorded ? tr("Recorded time") : tr("Event time"))
                    } else {
                        Label(model.state.recorded ? tr("Recorded time") : tr("Event time"),
                              systemImage: model.state.recorded ? "clock" : "calendar")
                    }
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

    /// Keep counters outside the drawing. Even a full window of simultaneous leaves
    /// never has a button covering a title, date, branch junction, or selection.
    private func lateral(_ frame: ChronologyFrame, axis: Chronology, onLeft: Bool) -> some View {
        let count = onLeft ? frame.hiddenLeft : frame.hiddenRight
        return Button {
            if let delta = frame.step(onLeft: onLeft, axis: axis) {
                model.handle(.pan(delta), workspace: workspace)
            }
        } label: {
            HStack(spacing: 3) {
                if onLeft { Image(systemName: "chevron.left") }
                if model.size.width >= 600 {
                    Text(verbatim: "+" + count.formatted(.number.notation(.compactName))).monospacedDigit()
                }
                if !onLeft { Image(systemName: "chevron.right") }
            }
        }
        .accessibilityLabel(fmt("Show %lld further items", count))
        .accessibilityIdentifier(onLeft ? "atlas.left" : "atlas.right")
        .help(tr("Pan to branches outside this window") + " · " + fmt("%lld items", count))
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
        if !many && model.size.width >= 530 {
            Text(verbatim: item.title).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: 175, alignment: .leading).layoutPriority(-1).help(Text(verbatim: item.title))
        }
        if isTree, item.kind == "folder", !many {
            if item.id != model.state.scope {
                if (model.catalog?.world.descendants[item.id] ?? 0) > 0 {
                    let folded = model.state.collapsed.contains(item.id)
                    Button { model.handle(.fold(item.id), workspace: workspace) } label: {
                        Image(systemName: folded ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left")
                    }
                    .accessibilityLabel(folded ? tr("Expand Branch") : tr("Collapse Branch"))
                    .accessibilityValue(folded ? tr("Collapsed") : tr("Expanded"))
                    .help(folded ? tr("Expand Branch") : tr("Collapse Branch"))
                    .accessibilityIdentifier("atlas.fold")
                }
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
            else { model.handle(.collect(item.ref), workspace: workspace) }
        } label: {
            if many { Text(fmt("Collect %lld items", workspace.context.listSelection.count)) }
            else { Label(tr("Add to Selection"), systemImage: "rectangle.stack.badge.plus").labelStyle(.iconOnly) }
        }
        .disabled(!many && workspace.selection.contains(item.ref))
        .help(tr("Add to Selection")).accessibilityIdentifier("atlas.selected.collect")
        Menu {
            if !many && item.kind == "folder" {
                Button(tr("New Folder…")) { model.handle(.newFolder(item.ref), workspace: workspace) }
                Button(tr("Import Here…")) { model.handle(.importInto(item.ref), workspace: workspace) }
                Button(tr("Rename Folder…")) { model.handle(.rename(item.ref), workspace: workspace) }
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
                Button(tr("Center on Item")) { model.handle(.locate(item.ref), workspace: workspace) }
                Button(isTree ? tr("Locate in Super Timeline") : tr("Locate in World Tree")) {
                    model.handle(.crossReference(item.ref), workspace: workspace)
                }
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
            .frame(minWidth: 40, idealWidth: 88, maxWidth: model.size.width < 710 ? 96 : 148)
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

    private struct Filter: Hashable {
        let query: String
        let mode: Destination
        let generation: Int
        let recorded: Bool
        let reversed: Bool
        let folders: Bool
    }

    @State private var items: [AtlasItem] = []
    @State private var searching = true
    @State private var limit = 100
    private var filter: Filter {
        Filter(query: query, mode: mode, generation: model.layoutVersion,
               recorded: model.state.recorded, reversed: model.state.timeline.reversed,
               folders: model.state.showFoldersInTime)
    }

    private func find(_ input: Filter) async {
        guard let catalog = model.catalog else { return }
        searching = true
        defer { if filter == input { searching = false } }
        let settings = model.state
        let job = Task.detached(priority: .userInitiated) { () throws -> [AtlasItem] in
            func matched<C: Collection>(_ collection: C) throws -> [AtlasItem] where C.Element == AtlasItem {
                var output = [AtlasItem]()
                if input.query.isEmpty { output.reserveCapacity(collection.count) }
                for (i, item) in collection.enumerated() {
                    if i.isMultiple(of: 128) { try Task.checkCancellation() }
                    if input.query.isEmpty || item.title.localizedCaseInsensitiveContains(input.query) {
                        output.append(item)
                    }
                }
                return output
            }
            if input.mode == .worldTree {
                if input.query.isEmpty { return catalog.world.items }
                return try matched(catalog.world.items)
            }
            let order = catalog.axis(for: settings).items
            return input.reversed ? try matched(order.reversed()) : try matched(order)
        }
        let matches = try? await withTaskCancellationHandler(operation: { try await job.value },
                                                             onCancel: { job.cancel() })
        if let matches, input == filter, !Task.isCancelled { items = matches; limit = 100 }
    }

    var body: some View {
        VStack(spacing: 0) {
            TextField(tr("Filter by title"), text: $query)
                .accessibilityIdentifier("atlas.filter")
                .textFieldStyle(.roundedBorder).padding(10)
            Divider()
            List {
                ForEach(items.prefix(limit)) { item in
                    row(item)
                }
                if items.count > limit { Button(tr("Load more")) { limit += 100 } }
            }
            .listStyle(.inset)
            .disabled(searching)
            .overlay {
                if searching { ProgressView().controlSize(.small) }
                else if items.isEmpty { ContentUnavailableView.search(text: query) }
            }
        }.task(id: filter) { await find(filter) }
    }

    private func row(_ item: AtlasItem) -> some View {
        HStack(spacing: 10) {
            Button {
                model.handle(.locate(item.ref), workspace: workspace)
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

    private func subtitle(_ item: AtlasItem) -> Text {
        guard let catalog = model.catalog else { return Text("") }
        if mode == .worldTree {
            let trail = catalog.world.ancestors(of: item.id).suffix(3).map(\.title)
            return Text(verbatim: trail.isEmpty ? Kind.name(item.kind) : trail.joined(separator: " › "))
        }
        let axis = catalog.axis(for: model.state)
        let prefix = !axis.recorded && item.occurredMS == nil ? tr("Recorded time") + " · " : ""
        let stamp = axis.timestamp(of: item)
        let display = ChronologyRuler.civilRange.contains(stamp) ?
            stamp.instant.formatted(date: .abbreviated, time: .standard) : String(stamp)
        return Text(verbatim: prefix + display)
    }
}
