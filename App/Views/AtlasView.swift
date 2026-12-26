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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var mode: Destination { workspace.context.browsing }
    private var isTree: Bool { mode == .worldTree }
    private var source: AtlasSource { AtlasSource(copy: session.location.id, generation: session.generation) }
    private var picked: AtlasItem? { model.visibleSelection(mode) }
    private var asList: Bool { model.isList(mode) }

    var body: some View {
        let frame = isTree || asList ? nil : model.timeFrame()
        VStack(spacing: 0) {
            AtlasHeader(workspace: workspace, session: session, model: model, time: frame)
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
                            diagram(catalog: catalog, layout: layout, time: frame, size: geometry.size)
                        }
                    } else { ProgressView(tr("Preparing view…")) }
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
                .clipped()
                .onChange(of: geometry.size, initial: true) { _, size in model.resize(to: size, mode: mode) }
            }
            Divider()
            AtlasFooter(workspace: workspace, session: session, model: model)
        }
        .task(id: source) { await model.load(workspace, session: session) }
        .onChange(of: reduceMotion, initial: true) {
            if reduceMotion { model.stopZoom() }
            model.animatesZoom = !reduceMotion
        }
        .onChange(of: mode) { _, _ in
            model.stopZoom()
            model.showIndex = false
            model.selected = workspace.focus?.object
            refreshOrder()
        }
        .onChange(of: model.state.timeline.reversed) { refreshOrder() }
        .onChange(of: model.state.recorded) { model.stopZoom(); refreshOrder() }
        .onChange(of: model.state.showFoldersInTime) { model.stopZoom(); refreshOrder() }
        .onChange(of: model.layoutVersion) { refreshOrder() }
        .onChange(of: model.loading) { if !model.loading { refreshOrder() } }
        .onChange(of: workspace.focus) { _, ref in
            model.selected = ref.flatMap { $0.library == session.store.id ? $0.object : nil }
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
        .onDisappear { model.stopZoom(); save() }
    }

    private func save() {
        guard workspace.session === session, model.catalog != nil, workspace.context.atlas != model.state else { return }
        workspace.context.atlas = model.state
    }

    private func refreshOrder() {
        guard model.catalog != nil, workspace.session === session else { return }
        model.refreshOrder(in: workspace)
    }

    @ViewBuilder private func diagram(catalog: AtlasCatalog, layout: WorldTree.Layout,
                                      time: ChronologyFrame?, size: CGSize) -> some View {
        let state = model.state
        let marks = time?.foldMarks(on: catalog.axis(for: state)) ?? []
        let selections = workspace.context.listSelection
        let ids = selections.count > 1 ? Set(selections.map(\.object)) : Set([picked?.id].compactMap { $0 })
        let plot = AtlasPlot(mode: mode, layout: layout, camera: state.tree, time: time,
                             foldMarks: marks, title: session.location.name,
                             selected: ids, primary: picked?.ref, collected: Set(workspace.selection), highContrast: contrast == .increased,
                             dark: scheme == .dark, size: size, usesRecordedTime: state.recorded)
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
            if isTree {
                Button(tr("New Folder…")) { workspace.requestFolder() }
                Button(tr("New Note…")) { workspace.requestRecord("note") }
            } else {
                Button(tr("New Event…")) { workspace.requestRecord("event") }
                if !model.state.showFoldersInTime && (model.catalog?.folders ?? 0) > 0 {
                    Button(tr("Include Folders")) { model.state.showFoldersInTime = true }
                }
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
            if frame.nodes.isEmpty {
                VStack(spacing: 10) {
                    Text(frame.folds.isEmpty ? tr("Between events") : tr("Branches outside this window")).font(.headline)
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
                        model.handle(.locate(axis.items[closest].ref), workspace: workspace)
                    }
                }
                .padding(14).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
