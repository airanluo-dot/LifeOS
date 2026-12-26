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
    private var projectionStamp: AtlasStamp?
    private var projectionGeneration: Int?
    private var generation = UUID()
    private var layoutToken = UUID()
    private var computingLayout = false
    @ObservationIgnored private var layoutWork: Task<WorldTree.Layout, Error>?
    private var pending: AtlasAction?
    private var queuedSteps = [Int]()
    @ObservationIgnored private weak var sourceSession: OpenLibrary?
    @ObservationIgnored var animatesZoom = false
    @ObservationIgnored private(set) var zoomTask: Task<Void, Never>?
    @ObservationIgnored private var zoomTarget: Double?

    func load(_ workspace: Workspace, session: OpenLibrary) async {
        stopZoom()
        let request = UUID()
        let sourceGeneration = session.generation
        generation = request
        sourceSession = session
        if !started {
            state = workspace.context.atlas ?? AtlasState()
            selected = workspace.focus?.object
            started = true
        }
        loading = true
        issue = nil
        defer { if request == generation { loading = false } }
        do {
            let prior = session.atlasMemo.value
            let snapshot = try await session.store.atlasSnapshot(ifChangedSince: prior?.stamp)
            try Task.checkCancellation()
            guard request == generation, sourceGeneration == session.generation, workspace.session === session else { return }
            guard let stamp = snapshot?.stamp ?? prior?.stamp else { throw LibraryError.corrupt }
            session.atlasMemo.observe(stamp)
            let newCatalog: AtlasCatalog
            if let snapshot {
                let job = Task.detached(priority: .userInitiated) { try AtlasCatalog(items: snapshot.items) }
                newCatalog = try await withTaskCancellationHandler(operation: { try await job.value },
                                                                    onCancel: { job.cancel() })
            } else if let prior {
                newCatalog = prior.catalog
            } else { throw LibraryError.corrupt }
            guard request == generation, sourceGeneration == session.generation,
                  !Task.isCancelled, workspace.session === session else { return }
            projectionStamp = stamp
            projectionGeneration = sourceGeneration
            catalog = newCatalog
            state.collapsed = state.collapsed.filter { newCatalog.world.item($0)?.kind == "folder" }
            if newCatalog.world.item(state.scope)?.kind != "folder" { state.scope = nil }
            if newCatalog.world.item(selected) == nil { selected = nil }
            let token = beginLayout()
            try await rebuild(token)
            guard generation == request, sourceGeneration == session.generation, !Task.isCancelled else { return }
            loadedGeneration = sourceGeneration
            queuedSteps.removeAll()
            selected = workspace.focus?.object
            if let action = workspace.atlasCommand?.action ?? pending {
                pending = nil
                workspace.atlasCommand = nil
                handle(action, workspace: workspace)
            }
            refreshOrder(in: workspace)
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
        defer {
            if layoutToken == token { computingLayout = false; layoutWork = nil }
        }
        if let previous = sourceSession?.atlasMemo.value, previous.stamp == projectionStamp,
           previous.layout.scope == options.scope, previous.collapsed == options.collapsed {
            layout = previous.layout
        } else {
            let job = Task.detached(priority: .userInitiated) {
                try catalog.world.layout(scope: options.scope, collapsed: options.collapsed)
            }
            layoutWork = job
            let next = try await withTaskCancellationHandler(operation: { try await job.value },
                                                             onCancel: { job.cancel() })
            try Task.checkCancellation()
            guard token == layoutToken, let session = sourceSession,
                  session.generation == projectionGeneration, let stamp = projectionStamp else {
                throw CancellationError()
            }
            layout = next
            session.atlasMemo.store(.init(stamp: stamp, catalog: catalog, layout: next, collapsed: options.collapsed))
        }
        layoutVersion &+= 1
    }

    private func relayout(in workspace: Workspace, reveal id: UUID? = nil, retaining parent: UUID? = nil) {
        let before = parent == nil ? nil : layout
        // An immediate new-note or import shortcut belongs to the requested branch
        // even if its replacement layout is still being computed.
        if let catalog, let layout, let loadedGeneration, workspace.context.browsing == .worldTree {
            workspace.atlasOrder = .tree(layout, destination: catalog.world.item(state.scope), generation: loadedGeneration)
        }
        let token = beginLayout()
        queuedSteps.removeAll()
        Task {
            do {
                try await rebuild(token)
                if let parent, let before, let layout {
                    state.tree.retain(parent, in: size, from: before, to: layout)
                }
                if let id, let layout, let node = layout.node(id) {
                    state.tree.reveal(node, in: size, on: layout)
                }
                let steps = queuedSteps
                queuedSteps.removeAll()
                guard workspace.context.browsing == .worldTree, workspace.session === sourceSession else { return }
                for step in steps { handle(.next(step), workspace: workspace) }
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
        let focus = mode == .superTimeline ? old.nodes.first { $0.id == selected } : nil
        if focus == nil && state.timeline.offsetX == 0 && state.timeline.zoom == 0 { return }
        let pin = focus ?? old.nodes.min { a, b in
            abs(a.rect.midX - size.width / 2) < abs(b.rect.midX - size.width / 2)
        }
        guard let pin, let moved = axis.node(for: pin.id, in: next, viewport: state.timeline, card: axisCard(in: next))
        else { return }
        let readable = CGRect(origin: .zero, size: next).insetBy(dx: 8, dy: 8)
        if state.timeline.offsetX == 0, state.timeline.zoom == 0, readable.contains(moved.rect) { return }
        func constrained(_ value: CGFloat, length: CGFloat, extent: CGFloat) -> CGFloat {
            let inset = min(length / 2, extent / 2 + 8)
            return min(length - inset, max(inset, value))
        }
        let targetX = constrained(next.width * pin.rect.midX / size.width, length: next.width, extent: moved.rect.width)
        let targetY = constrained(next.height * pin.rect.midY / size.height, length: next.height, extent: moved.rect.height)
        let shiftColumn = moved.rect.minX < 8 || moved.rect.maxX > next.width - 8
        let dx = state.timeline.offsetX != 0 || shiftColumn ? targetX - moved.rect.midX : 0
        let dy = state.timeline.zoom > 0 || (focus != nil && !readable.contains(moved.rect) && !shiftColumn)
            ? targetY - moved.rect.midY : 0
        // The new geometry may already have clamped a very distant horizontal offset.
        // Rebase before applying the delta measured in that geometry.
        state.timeline.offsetX = Double(moved.anchor.x - next.width / 2)
        state.timeline.pan(by: CGSize(width: dx, height: dy), in: next, on: axis, card: axisCard(in: next))
    }

    func refreshOrder(in workspace: Workspace) {
        guard let catalog, let loadedGeneration, loadedGeneration == workspace.session?.generation else { return }
        let mode = workspace.context.browsing
        guard mode.isSpatial, mode != .worldTree || (!computingLayout && layout?.scope == state.scope) else { return }
        let order: AtlasOrder
        if mode == .worldTree, let layout {
            order = .tree(layout, destination: catalog.world.item(state.scope), generation: loadedGeneration)
        } else {
            order = .timeline(catalog.axis(for: state), reversed: state.timeline.reversed)
        }
        workspace.atlasOrder = order
        let before = workspace.context.listSelection
        let kept = order.sorted(before)
        let retained = Set(kept)
        if let fallback = kept.first, workspace.context.navigation.current.map({ retained.contains($0.ref) }) != true {
            workspace.context.navigate(to: fallback, reason: mode.title)
        }
        if workspace.context.listSelection != retained { workspace.context.listSelection = retained }
        selected = workspace.focus?.object
    }

    func timeFrame() -> ChronologyFrame? {
        catalog?.axis(for: state).layout(in: size, viewport: state.timeline, card: axisCard(), foldEdges: true)
    }

    func hasContent(_ mode: Destination) -> Bool {
        guard let catalog, layout != nil, issue == nil else { return false }
        if mode == .worldTree { return !catalog.world.items.isEmpty }
        return !catalog.axis(for: state).items.isEmpty
    }

    func canZoom(_ mode: Destination, inward: Bool) -> Bool {
        guard hasContent(mode), !isList(mode) else { return false }
        let limits = zoomRange(mode)
        let value = currentZoom(mode)
        return inward ? value < limits.upperBound : value > limits.lowerBound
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
        let exponent = currentZoom(mode)
        let percent = exp2(exponent) * 100
        if percent >= 1_000_000 { return String(format: "%.3g×", exp2(exponent)) }
        if percent < 10 { return String(format: "%.2f%%", percent) }
        if abs(percent.rounded() - percent) < 0.005 { return String(format: "%.0f%%", percent) }
        return String(format: "%.1f%%", percent)
    }

    private func zoomRange(_ mode: Destination) -> ClosedRange<Double> {
        if mode == .worldTree, let layout { return state.tree.range(in: size, for: layout) }
        guard let catalog else { return 0...40 }
        let geometry = state.timeline.geometry(in: size, axis: catalog.axis(for: state), card: axisCard())
        return 0...max(1, geometry.maximumZoom)
    }

    private func currentZoom(_ mode: Destination) -> Double {
        let bounds = zoomRange(mode)
        let value = mode == .worldTree ? state.tree.exponent : state.timeline.zoom
        return max(bounds.lowerBound, min(bounds.upperBound, value))
    }

    /// A signed logarithmic mapping reserves more travel around fit while keeping
    /// every scale reachable with both the slider and direct manipulation.
    private func sliderRange(_ mode: Destination) -> ClosedRange<Double> {
        let allowed = zoomRange(mode)
        return (-log1p(-allowed.lowerBound))...log1p(allowed.upperBound)
    }

    func sliderPosition(_ mode: Destination) -> Double {
        let z = currentZoom(mode)
        let range = sliderRange(mode)
        let coordinate = z < 0 ? -log1p(-z) : log1p(z)
        return max(0, min(1, (coordinate - range.lowerBound) / (range.upperBound - range.lowerBound)))
    }

    func setSlider(_ value: Double, workspace: Workspace) {
        let mode = workspace.context.browsing
        guard value.isFinite, mode.isSpatial else { return }
        stopZoom()
        let range = sliderRange(mode)
        let coordinate = range.lowerBound + min(1, max(0, value)) * (range.upperBound - range.lowerBound)
        let target = coordinate < 0 ? -expm1(-coordinate) : expm1(coordinate)
        zoom(by: exp2(target - currentZoom(mode)), at: nil, mode: mode)
    }

    func stopZoom() {
        zoomTask?.cancel()
        zoomTask = nil
        zoomTarget = nil
    }

    /// A notched wheel or a key sends separated impulses. Interpolate magnification
    /// in log space, accumulating rapid repetitions. Pinches and sliders never wait
    /// for an animation. Respect the system Reduce Motion preference.
    private func nudge(_ step: Double, at point: CGPoint?, mode: Destination) {
        guard step.isFinite else { return }
        let start = currentZoom(mode), range = zoomRange(mode)
        let target = min(range.upperBound, max(range.lowerBound, (zoomTarget ?? start) + step))
        stopZoom()
        guard animatesZoom, abs(target - start) > 1e-6 else {
            zoom(by: exp2(target - start), at: point, mode: mode)
            return
        }
        zoomTarget = target
        let duration = point == nil ? 0.16 : 0.095
        let begin = ContinuousClock.now
        zoomTask = Task { [weak self] in
            while !Task.isCancelled {
                let elapsed = begin.duration(to: .now).components
                let t = min(1, (Double(elapsed.seconds) + Double(elapsed.attoseconds) * 1e-18) / duration)
                let remainder = 1 - t
                let goal = target - (target - start) * remainder * remainder * remainder
                guard let self else { return }
                self.zoom(by: exp2(goal - self.currentZoom(mode)), at: point, mode: mode)
                if t >= 1 {
                    self.zoomTarget = nil
                    self.zoomTask = nil
                    return
                }
                do { try await Task.sleep(for: .milliseconds(8)) } catch { return }
            }
        }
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
        guard mode.isSpatial, let session = workspace.session else { return }
        if let sourceSession, session !== sourceSession { return }
        // Collect the displayed pin even while another window is publishing a revision.
        // Never re-resolve a delayed input against a newer head of the same object.
        if case .collect(let displayed) = action,
           catalog?.world.item(displayed.object)?.ref == displayed {
            workspace.collect([displayed])
            return
        }
        guard let catalog, let layout, loadedGeneration == session.generation else {
            switch action {
            case .locate, .reveal, .focus, .root, .fit, .reverse, .toggleList, .zoomIn, .zoomOut:
                pending = action
            case .pan, .zoom, .wheelZoom, .next: break
            default: workspace.notice = Notice(WorkspaceError.stale)
            }
            return
        }
        guard action.pins.allSatisfy({ catalog.world.item($0.object)?.ref == $0 }) else {
            workspace.notice = Notice(WorkspaceError.stale)
            return
        }
        let isTree = mode == .worldTree
        if isList(mode) {
            switch action {
            case .fit, .zoomIn, .zoomOut:
                if isTree { state.treeList = false } else { state.timeList = false }
            default: break
            }
        }
        let world = catalog.world, axis = catalog.axis(for: state)
        switch action {
        case .zoomIn: nudge(0.5, at: nil, mode: mode); return
        case .zoomOut: nudge(-0.5, at: nil, mode: mode); return
        case let .wheelZoom(factor, point): nudge(log2(factor), at: point, mode: mode); return
        default: stopZoom()
        }
        switch action {
        case .fit:
            if isTree { state.tree.fit() } else { state.timeline.fit() }
        case .zoomIn, .zoomOut, .wheelZoom: break
        case let .zoom(factor, point): zoom(by: factor, at: point, mode: mode)
        case let .pan(delta):
            if isTree { state.tree.pan(by: delta, in: size, on: layout) }
            else { state.timeline.pan(by: delta, in: size, on: axis, card: axisCard()) }
        case .root:
            state.focus(nil, in: world)
            relayout(in: workspace)
        case .reverse:
            state.timeline.reverse(in: size, on: axis)
        case .toggleList:
            if isTree { state.treeList.toggle() } else { state.timeList.toggle() }
        case .crossReference(let ref):
            workspace.context.atlas = state
            Task { await workspace.locate(ref, in: isTree ? .superTimeline : .worldTree) }
        case .locate(let ref):
            handle(.reveal(ref.object), workspace: workspace)
        case .reveal(let id):
            guard let item = world.item(id) else { return }
            showIndex = false
            selected = id
            if isTree {
                state.treeList = false
                state.reveal(id, in: world)
                if let node = layout.node(id) { state.tree.reveal(node, in: size, on: layout) }
                else { relayout(in: workspace, reveal: id) }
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
            relayout(in: workspace)
        case .fold(let id):
            if let item = world.item(id) {
                selected = workspace.selectAtlasItem(item.ref, extending: false)
            }
            state.toggle(id, in: world)
            relayout(in: workspace, retaining: id)
        case let .select(ref, extending):
            selected = workspace.selectAtlasItem(ref, extending: extending)
        case let .open(ref):
            if world.item(ref.object)?.kind == "folder" && isTree {
                handle(.focus(ref.object), workspace: workspace)
            } else {
                workspace.context.atlas = state
                workspace.openAtlasItem(ref)
            }
        case .collect(let ref):
            workspace.collect([ref])
        case .newEvent(let time):
            guard !isTree, !state.recorded else { return }
            workspace.requestRecord("event", at: time)
        case .newNote(let ref):
            guard isTree else { return }
            workspace.requestRecord("note", under: world.item(ref?.object))
        case .newFolder(let ref):
            workspace.requestFolder(under: ref)
        case .rename(let ref):
            workspace.prompt = Prompt(.organize(.rename(ref)))
        case .move(let ref):
            workspace.prompt = Prompt(.organize(.move([ref])))
        case let .moveTo(ref, target):
            workspace.prompt = Prompt(.organize(.reparent(ref, target)))
        case .importInto(let ref):
            workspace.importFolderRequest = ref
        case let .next(step):
            if isTree {
                if computingLayout { queuedSteps.append(step); return }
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
