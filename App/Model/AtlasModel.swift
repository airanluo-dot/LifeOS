import Foundation
import LifeCore
import Observation

/// Screen-level commands compose with the same Workspace navigation and collection as every reader.
@MainActor @Observable
final class AtlasModel {
    var state = AtlasState()
    var catalog: AtlasCatalog?
    var layout: WorldTree.Layout?
    var size = CGSize.zero
    var selected: UUID?
    var loading = false
    var issue: String?
    var showIndex = false
    var indexQuery = ""
    private var started = false
    private var generation = UUID()
    private var layoutToken = UUID()
    private var pending: AtlasAction?

    func load(_ workspace: Workspace, session: OpenLibrary) async {
        let request = UUID()
        generation = request
        if !started {
            state = workspace.context.atlas ?? AtlasState()
            selected = workspace.focus?.object
            started = true
        }
        loading = true
        issue = nil
        defer { if request == generation { loading = false } }
        do {
            let store = session.store
            let items = try await store.atlasItems()
            try Task.checkCancellation()
            let job = Task.detached(priority: .userInitiated) { try AtlasCatalog(items: items) }
            let newCatalog = try await withTaskCancellationHandler(operation: { try await job.value },
                                                                   onCancel: { job.cancel() })
            guard request == generation, !Task.isCancelled, workspace.session === session else { return }
            catalog = newCatalog
            state.collapsed = state.collapsed.filter { newCatalog.world.item($0)?.kind == "folder" }
            if newCatalog.world.item(state.scope)?.kind != "folder" { state.scope = nil }
            if newCatalog.world.item(selected) == nil { selected = nil }
            try await rebuild()
            guard generation == request, !Task.isCancelled else { return }
            if let action = pending ?? workspace.atlasCommand?.action {
                pending = nil
                workspace.atlasCommand = nil
                handle(action, workspace: workspace)
            }
        } catch is CancellationError { }
        catch { if generation == request { issue = userMessage(error) } }
    }

    private func rebuild() async throws {
        guard let catalog else { return }
        let token = UUID()
        layoutToken = token
        let options = state
        let job = Task.detached(priority: .userInitiated) {
            try catalog.world.layout(scope: options.scope, collapsed: options.collapsed)
        }
        let next = try await withTaskCancellationHandler(operation: { try await job.value },
                                                         onCancel: { job.cancel() })
        if token == layoutToken { layout = next }
    }

    private func relayout(reveal id: UUID? = nil) {
        Task {
            do {
                try await rebuild()
                if let id, let layout, let node = layout.node(id) {
                    state.tree.reveal(node, in: size, on: layout)
                }
            } catch is CancellationError { }
            catch { issue = userMessage(error) }
        }
    }

    func axisCard() -> CGSize {
        CGSize(width: min(184, max(124, size.width * 0.18)), height: 54)
    }

    func timeFrame() -> ChronologyFrame? {
        catalog?.axis(for: state).layout(in: size, viewport: state.timeline, card: axisCard())
    }

    func items(for mode: Destination) -> [AtlasItem] {
        guard let catalog else { return [] }
        if mode == .worldTree { return catalog.world.items }
        let ordered = catalog.axis(for: state).items
        return state.timeline.reversed ? Array(ordered.reversed()) : ordered
    }

    func isList(_ mode: Destination) -> Bool {
        mode == .worldTree ? state.treeList : state.timeList
    }

    func visibleSelection(_ mode: Destination) -> AtlasItem? {
        guard let catalog, let selected else { return nil }
        if mode == .worldTree {
            guard layout?.lookup[selected] != nil else { return nil }
            return catalog.world.item(selected)
        }
        return catalog.axis(for: state).item(id: selected)
    }

    func zoomLabel(_ mode: Destination) -> String {
        let exponent = mode == .worldTree ? state.tree.exponent : state.timeline.zoom
        let percent = exp2(exponent) * 100
        if percent >= 1_000_000 { return String(format: "%.3g×", exp2(exponent)) }
        if percent < 10 { return String(format: "%.2f%%", percent) }
        if abs(percent.rounded() - percent) < 0.005 { return String(format: "%.0f%%", percent) }
        return String(format: "%.1f%%", percent)
    }

    /// Allocate more physical slider travel near fit, while retaining a continuous, high-range lens.
    func sliderPosition(_ mode: Destination) -> Double {
        let z = mode == .worldTree ? state.tree.exponent : state.timeline.zoom
        let start = mode == .worldTree ? -3.0 : 0.0
        return max(0, min(1, log1p(max(0, z - start)) / log1p(maximum(mode) - start)))
    }

    private func maximum(_ mode: Destination) -> Double {
        if mode == .worldTree, let layout {
            let span = max(1, abs(layout.bounds.minX), abs(layout.bounds.minY), abs(layout.bounds.maxX))
            return max(8, log2(1 / (Double(span).ulp * 8 * Double(state.tree.fitScale(in: size, for: layout)))))
        }
        guard let catalog else { return 40 }
        return max(1, state.timeline.geometry(in: size, axis: catalog.axis(for: state), card: axisCard()).maximumZoom)
    }

    func setSlider(_ value: Double, workspace: Workspace) {
        let mode = workspace.context.browsing
        let start = mode == .worldTree ? -3.0 : 0.0
        let target = start + expm1(value * log1p(maximum(mode) - start))
        let previous = mode == .worldTree ? state.tree.exponent : state.timeline.zoom
        zoom(by: exp2(target - previous), at: nil, mode: mode)
    }

    private func zoom(by factor: Double, at anchor: CGPoint?, mode: Destination) {
        guard let catalog, size.width > 0, size.height > 0 else { return }
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        if mode == .worldTree {
            guard let layout else { return }
            let focus = selected.flatMap { layout.node($0) }.map { state.tree.screen($0.center, in: size, on: layout) }
            let onScreen = focus.flatMap { CGRect(origin: .zero, size: size).contains($0) ? $0 : nil }
            state.tree.magnify(by: factor, at: anchor ?? onScreen ?? center, in: size, on: layout)
        } else {
            let axis = catalog.axis(for: state)
            let frame = axis.layout(in: size, viewport: state.timeline, card: axisCard())
            let current = frame.nodes.first(where: { $0.id == selected })
            let nearest = frame.nodes.min { abs($0.anchor.y - center.y) < abs($1.anchor.y - center.y) }
            let pivot = anchor ?? current?.anchor ?? nearest?.anchor ?? center
            state.timeline.magnify(by: factor, at: pivot, in: size, on: axis, card: axisCard(),
                                      tracking: anchor == nil ? (current?.id ?? nearest?.id) : nil)
        }
    }

    func handle(_ action: AtlasAction, workspace: Workspace) {
        let mode = workspace.context.browsing
        guard mode.isSpatial else { return }
        guard let catalog, let layout else { pending = action; return }
        let isTree = mode == .worldTree
        let world = catalog.world, axis = catalog.axis(for: state)
        switch action {
        case .fit:
            if isTree { state.tree.fit() } else { state.timeline.fit() }
        case .zoomIn: zoom(by: sqrt(2), at: nil, mode: mode)
        case .zoomOut: zoom(by: 1 / sqrt(2), at: nil, mode: mode)
        case let .zoom(factor, point): zoom(by: factor, at: point, mode: mode)
        case let .pan(delta):
            if isTree { state.tree.pan(by: delta, in: size, on: layout) }
            else { state.timeline.pan(by: delta, in: size, on: axis, card: axisCard()) }
        case .root:
            state.focus(nil, in: world)
            relayout()
        case .reverse:
            state.timeline.reverse(in: size, on: axis)
        case .toggleList:
            if isTree { state.treeList.toggle() } else { state.timeList.toggle() }
        case .reveal(let id):
            guard let item = world.item(id) else { return }
            showIndex = false
            selected = id
            if isTree {
                state.treeList = false
                state.reveal(id, in: world)
                if let node = layout.node(id) { state.tree.reveal(node, in: size, on: layout) }
                else { relayout(reveal: id) }
            } else {
                state.timeList = false
                if item.kind == "folder" { state.showFoldersInTime = true }
                state.timeline.center(on: id, in: size, axis: catalog.axis(for: state), card: axisCard())
            }
            workspace.selectAtlasItem(item.ref, extending: false)
        case .focus(let id):
            guard world.item(id)?.kind == "folder" else { return }
            state.treeList = false
            state.focus(id, in: world)
            selected = id
            relayout()
        case .fold(let id):
            state.toggle(id, in: world)
            state.tree.fit()
            relayout()
        case let .select(id, extending):
            guard let item = world.item(id) else { return }
            selected = id
            workspace.selectAtlasItem(item.ref, extending: extending)
        case let .open(id):
            guard let item = world.item(id) else { return }
            if item.kind == "folder" && isTree {
                workspace.selectAtlasItem(item.ref, extending: false)
                handle(.focus(id), workspace: workspace)
            } else {
                workspace.context.atlas = state
                workspace.openAtlasItem(item.ref)
            }
        case .collect(let id):
            if let item = world.item(id) { workspace.collect([item.ref]) }
        case .newFolder(let id):
            workspace.requestFolder(under: world.item(id)?.ref)
        case .rename(let id):
            if let ref = world.item(id)?.ref { workspace.prompt = Prompt(.organize(.rename(ref))) }
        case .move(let id):
            if let ref = world.item(id)?.ref { workspace.prompt = Prompt(.organize(.move([ref]))) }
        case let .moveTo(id, parent):
            guard let ref = world.item(id)?.ref, let target = world.item(parent)?.ref else { return }
            workspace.prompt = Prompt(.organize(.reparent(ref, target)))
        case .importInto(let id):
            if let ref = world.item(id)?.ref { workspace.importFolderRequest = ref }
        case let .next(step):
            if isTree {
                let count = layout.nodes.count
                guard count > 1 else { return }
                let start = selected.flatMap { layout.lookup[$0] } ?? (step > 0 ? 0 : count)
                if let id = layout.nodes[max(1, min(count - 1, start + step))].item?.id {
                    handle(.reveal(id), workspace: workspace)
                }
            } else {
                let direction = state.timeline.reversed ? -step : step
                let start = selected.flatMap { axis.position[$0] } ?? (direction > 0 ? -1 : axis.items.count)
                if !axis.items.isEmpty {
                    handle(.reveal(axis.items[max(0, min(axis.items.count - 1, start + direction))].id), workspace: workspace)
                }
            }
        case .clear:
            selected = nil
            workspace.context.listSelection = []
        }
    }
}
