import LifeCore
import SwiftUI

private struct AtlasSource: Hashable {
    let copy: UUID
    let generation: Int
}

struct AtlasView: View {
    @Bindable var workspace: Workspace
    let session: OpenLibrary
    @State private var model = AtlasModel()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityContrast) private var contrast

    private var mode: Destination { workspace.context.browsing }
    private var isTree: Bool { mode == .worldTree }
    private var source: AtlasSource { AtlasSource(copy: session.location.id, generation: session.generation) }
    private var picked: AtlasItem? { model.visibleSelection(mode) }
    private var asList: Bool { model.isList(mode) }

    var body: some View {
        VStack(spacing: 0) {
            AtlasHeader(workspace: workspace, session: session, model: model)
            Divider()
            GeometryReader { geometry in
                ZStack {
                    if let issue = model.issue {
                        ContentUnavailableView {
                            Label(tr("Unable to load items"), systemImage: "exclamationmark.triangle")
                        } description: { Text(issue) } actions: {
                            Button(tr("Try Again")) { Task { await model.load(workspace, session: session) } }
                        }
                    } else if let catalog = model.catalog, let layout = model.layout {
                        let axis = catalog.axis(for: model.state)
                        let empty = isTree ? catalog.world.items.isEmpty : axis.items.isEmpty
                        if empty { emptyLibrary }
                        else if asList {
                            AtlasIndex(workspace: workspace, model: model, mode: mode, compact: false)
                        } else {
                            diagram(catalog: catalog, layout: layout, size: geometry.size)
                        }
                    } else { ProgressView(tr("Preparing view…")) }
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
                .clipped()
                .onChange(of: geometry.size, initial: true) { _, size in model.size = size }
            }
            Divider()
            AtlasFooter(workspace: workspace, session: session, model: model)
        }
        .task(id: source) { await model.load(workspace, session: session) }
        .onChange(of: mode) { _, _ in
            model.showIndex = false
            model.indexQuery = ""
            model.selected = workspace.focus?.object
            refreshOrder()
        }
        .onChange(of: model.state.timeline.reversed) { refreshOrder() }
        .onChange(of: model.state.recorded) { refreshOrder() }
        .onChange(of: model.state.showFoldersInTime) { refreshOrder() }
        .onChange(of: model.loading) { if !model.loading { refreshOrder() } }
        .onChange(of: workspace.focus) { _, ref in
            if let ref, ref.library == session.store.id {
                model.selected = ref.object
            }
        }
        .onChange(of: workspace.atlasCommand) { _, command in
            guard let command else { return }
            workspace.atlasCommand = nil
            model.handle(command.action, workspace: workspace)
        }
        .onChange(of: workspace.importFolderRequest) { _, ref in
            guard let ref else { return }
            workspace.importFolderRequest = nil
            workspace.chooseImport(under: ref)
        }
        .task(id: model.state) {
            do {
                try await Task.sleep(for: .milliseconds(180))
                save()
            } catch { }
        }
        .onDisappear { save() }
    }

    private func save() {
        guard workspace.session === session, model.catalog != nil, workspace.context.atlas != model.state else { return }
        workspace.context.atlas = model.state
    }

    private func refreshOrder() {
        guard model.catalog != nil, workspace.session === session else { return }
        workspace.localOrder = model.items(for: mode).map(\.ref)
    }

    @ViewBuilder private func diagram(catalog: AtlasCatalog, layout: WorldTree.Layout, size: CGSize) -> some View {
        let state = model.state
        let time = isTree ? nil : catalog.axis(for: state).layout(in: size, viewport: state.timeline, card: model.axisCard())
        let selections = workspace.context.listSelection
        let ids = selections.count > 1 ? Set(selections.map(\.object)) : Set([picked?.id].compactMap { $0 })
        let plot = AtlasPlot(mode: mode, layout: layout, camera: state.tree, time: time,
                             reversed: state.timeline.reversed, title: session.location.name,
                             selected: ids, collected: Set(workspace.selection), highContrast: contrast == .increased,
                             dark: scheme == .dark, size: size)
        AtlasSurface(plot: plot) { action in model.handle(action, workspace: workspace) }
            .frame(width: size.width, height: size.height)
            .overlay {
                if let time {
                    TimeEdges(frame: time, workspace: workspace, model: model)
                }
            }
            .overlay(alignment: .topTrailing) {
                if model.loading { ProgressView().controlSize(.small).padding(8) }
            }
    }

    private var emptyLibrary: some View {
        ContentUnavailableView {
            Label(isTree ? tr("Grow your first branch") : tr("No dates to show"), systemImage: mode.symbol)
        } description: {
            Text(isTree ? tr("Import a folder to keep its branches, or create a folder here.")
                 : tr("Add a record or show folders. Items without event dates use their recorded time."))
        } actions: {
            Button(tr("Import Files…")) { workspace.chooseImport() }
            if isTree { Button(tr("New Folder…")) { workspace.requestFolder() } }
            else if !model.state.showFoldersInTime {
                Button(tr("Include Folders")) { model.state.showFoldersInTime = true }
            }
        }
    }
}

private struct TimeEdges: View {
    let frame: ChronologyFrame
    let workspace: Workspace
    let model: AtlasModel

    /// Counts describe only material outside this viewport. They never change the frozen selection.
    var body: some View {
        ZStack {
            if frame.hiddenLeft > 0 { lateral(.leading, count: frame.hiddenLeft) }
            if frame.hiddenRight > 0 { lateral(.trailing, count: frame.hiddenRight) }
            if frame.nodes.isEmpty {
                VStack(spacing: 10) {
                    Text(tr("Between events")).font(.headline)
                    Button(tr("Find Nearest Event")) {
                        guard let axis = model.catalog?.axis(for: model.state), !axis.items.isEmpty else { return }
                        let stamp = frame.time(atY: model.size.height / 2)
                        var lo = 0, hi = axis.items.count
                        while lo < hi {
                            let mid = lo + (hi - lo) / 2
                            if axis.times[mid] < stamp { lo = mid + 1 } else { hi = mid }
                        }
                        let before = max(0, lo - 1)
                        let after = min(axis.items.count - 1, lo)
                        let closest = abs(frame.y(for: axis.times[before]) - model.size.height / 2) <
                            abs(frame.y(for: axis.times[after]) - model.size.height / 2) ? before : after
                        model.handle(.reveal(axis.items[closest].id), workspace: workspace)
                    }
                }
                .padding(14).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func lateral(_ edge: HorizontalEdge, count: Int) -> some View {
        Button {
            let sign: CGFloat = edge == .leading ? 1 : -1
            model.handle(.pan(CGSize(width: sign * (model.axisCard().width + 58), height: 0)), workspace: workspace)
        } label: {
            HStack(spacing: 3) {
                if edge == .leading { Image(systemName: "chevron.left") }
                Text(verbatim: "+\(count)").monospacedDigit()
                if edge == .trailing { Image(systemName: "chevron.right") }
            }
        }
        .controlSize(.small)
        .accessibilityLabel(fmt("Show %lld further items", count))
        .help(tr("Pan to branches outside this window"))
        .padding(6)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: edge == .leading ? .leading : .trailing)
    }
}
