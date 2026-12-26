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
    var layoutVersion = 0
    private var started = false
    private var loadedGeneration: Int?
    private var generation = UUID()
    private var layoutToken = UUID()
    private var computingLayout = false
    @ObservationIgnored private var layoutWork: Task<WorldTree.Layout, Error>?
    private var pending: AtlasAction?

    func load(_ workspace: Workspace, session: OpenLibrary) async {
        let request = UUID()
        let sourceGeneration = session.generation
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
            let token = beginLayout()
            try await rebuild(token)
            guard generation == request, sourceGeneration == session.generation, !Task.isCancelled else { return }
            loadedGeneration = sourceGeneration
            let current = workspace.context.listSelection.filter { newCatalog.world.item($0.object)?.ref == $0 }
            if current != workspace.context.listSelection { workspace.context.listSelection = current }
            selected = workspace.focus?.object
            if let action = pending ?? workspace.atlasCommand?.action {
                pending = nil
                workspace.atlasCommand = nil
                handle(action, workspace: workspace)
            }
        } catch is CancellationError { }
        catch { if generation == request { issue = userMessage(error) } }
    }

    private func beginLayout() -> UUID {
        layoutWork?.cancel()
        layoutToken = UUID()
        computingLayout = true
        return layoutToken
    }

    private func rebuild(_ token: UUID) async throws {
        guard let catalog, token == layoutToken else { throw CancellationError() }
        let options = state
        let job = Task.detached(priority: .userInitiated) {
            try catalog.world.layout(scope: options.scope, collapsed: options.collapsed)
        }
        layoutWork = job
        defer {
            if layoutToken == token { computingLayout = false; layoutWork = nil }
        }
        let next = try await withTaskCancellationHandler(operation: { try await job.value },
                                                         onCancel: { job.cancel() })
        guard token == layoutToken else { throw CancellationError() }
        layout = next
        layoutVersion &+= 1
    }

    private func relayout(reveal id: UUID? = nil) {
        let token = beginLayout()
        Task {
            do {
                try await rebuild(token)
                if let id, let layout, let node = layout.node(id) {
                    state.tree.reveal(node, in: size, on: layout)
                }
            } catch is CancellationError { }
            catch { issue = userMessage(error) }
        }
    }

    func axisCard(in viewport: CGSize? = nil) -> CGSize {
        ChronologyGeometry.card(in: viewport ?? size)
    }

    /// Recompute horizontal translation from a visible item's identity when a window or
    /// inspector changes the packing width. Retaining a raw x offset can strand distant lanes.
    func resize(to next: CGSize, mode: Destination) {
        guard next.width > 0, next.height > 0, next.width.isFinite, next.height.isFinite else { return }
        defer { size = next }
        guard next != size, let catalog, size.width > 0, size.height > 0 else { return }
        let axis = catalog.axis(for: state)
        let old = axis.layout(in: size, viewport: state.timeline, card: axisCard(), foldEdges: true)
        let pin = old.nodes.first(where: { $0.id == selected }) ?? old.nodes.min { a, b in
            abs(a.rect.midX - size.width / 2) < abs(b.rect.midX - size.width / 2)
        }
        guard let pin, let moved = axis.node(for: pin.id, in: next, viewport: state.timeline, card: axisCard(in: next))
        else { return }
        let nextBounds = CGRect(origin: .zero, size: next)
        if state.timeline.offsetX == 0, state.timeline.zoom == 0, nextBounds.intersects(moved.rect) { return }
        let targetX = next.width * pin.rect.midX / size.width
        let targetY = next.height * pin.rect.midY / size.height
        let dx = state.timeline.offsetX != 0 || !nextBounds.intersects(moved.rect) ? targetX - moved.rect.midX : 0
        let dy = state.timeline.zoom > 0 ? targetY - moved.rect.midY : 0
        // The new geometry may already have clamped a very distant horizontal offset.
        // Rebase before applying the delta measured in that geometry.
        state.timeline.offsetX = Double(moved.anchor.x - next.width / 2)
        state.timeline.pan(by: CGSize(width: dx, height: dy), in: next, on: axis, card: axisCard(in: next))
    }

    func refreshOrder(in workspace: Workspace) {
        guard let catalog, loadedGeneration == workspace.session?.generation else { return }
        let mode = workspace.context.browsing
        guard mode.isSpatial, mode != .worldTree || (!computingLayout && layout?.scope == state.scope) else { return }
        let order: [Reference]
        if mode == .worldTree, let layout {
            order = layout.nodes.compactMap { $0.item?.ref }
        } else {
            let sequence = catalog.axis(for: state).items
            order = state.timeline.reversed ? sequence.reversed().map(\.ref) : sequence.map(\.ref)
        }
        workspace.localOrder = order
        let before = workspace.context.listSelection
        let retained = before.filter { ref in
            if mode == .worldTree { return layout?.node(ref.object)?.item?.ref == ref }
            return catalog.axis(for: state).item(id: ref.object)?.ref == ref
        }
        if before != retained {
            if let active = workspace.context.navigation.current?.ref, !retained.contains(active),
               let fallback = order.first(where: retained.contains) {
                workspace.context.navigate(to: fallback, reason: mode.title)
            }
            workspace.context.listSelection = retained
        }
        selected = workspace.focus?.object
    }

    func timeFrame() -> ChronologyFrame? {
        catalog?.axis(for: state).layout(in: size, viewport: state.timeline, card: axisCard(), foldEdges: true)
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
            let frame = axis.layout(in: size, viewport: state.timeline, card: axisCard(), foldEdges: true)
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
        guard let catalog, let layout, loadedGeneration == workspace.session?.generation else {
            pending = action
            return
        }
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
            if let item = world.item(id) { selected = workspace.selectAtlasItem(item.ref, extending: false) }
            relayout()
        case .fold(let id):
            if let item = world.item(id) {
                selected = workspace.selectAtlasItem(item.ref, extending: false)
            }
            state.toggle(id, in: world)
            state.tree.fit()
            relayout()
        case let .select(id, extending):
            guard let item = world.item(id) else { return }
            selected = workspace.selectAtlasItem(item.ref, extending: extending)
        case let .open(id):
            guard let item = world.item(id) else { return }
            if item.kind == "folder" && isTree {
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
                let lower = layout.scope == nil ? 1 : 0
                guard count > lower else { return }
                let start = selected.flatMap { layout.lookup[$0] } ?? (step > 0 ? lower - 1 : count)
                if let id = layout.nodes[max(lower, min(count - 1, start + step))].item?.id {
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
