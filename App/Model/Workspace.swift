import Foundation
import LifeCore
import LifeAgent
import Observation

struct Prompt: Identifiable {
    enum Content {
        case importFiles(ImportBatch)
        case organize(FolderIntent)
        case edit(Record?, String)
        case atlasDraft(AtlasDraft)
        case transcript(Record)
        case addRegion(Record, Anchor, String)
        case relate(Reference, Reference?)
        case save(Capture)
        case compare(Record, Record)
        case handoff([Reference])
        case batch([Reference])
        case reminder([Reference])
        case scheduled(ReviewTicket)
        case compose([URL])
        case migrated([Reference])
        case saveQuery(SavedSearch)
        case pasteLink
        case chooseCopy(Reference, [UUID])
        case extensions
        case libraryCheck
        case trash
        case exportLibrary
        case restoreLibrary(URL)
        case backup
        case restoreBackup(URL)
    }

    let id = UUID()
    let content: Content
    init(_ content: Content) { self.content = content }
}

@MainActor
@Observable
final class Workspace {
    let shelf: LibraryShelf
    private(set) var window: UUID
    private(set) var session: OpenLibrary?
    var context = WindowContext() {
        didSet {
            if let order = atlasOrder, order.mode != context.browsing { atlasOrder = nil }
            scheduleSave()
        }
    }
    var notice: Notice?
    var prompt: Prompt?
    private(set) var activity: String?
    private(set) var started = false
    var pinnedSource: Reference?
    var playOnOpen: Reference?
    var localOrder: [Reference] = []
    var atlasOrder: AtlasOrder?
    var findRequest = UUID()
    var controlCommand: ControlCommandRequest?
    var atlasCommand: AtlasCommand?
    var importFolderRequest: Reference?
    var previewRequest = UUID()
    let review = ReviewSession()
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var activeTask: Task<Void, Never>?
    @ObservationIgnored private var pendingLink: URL?
    @ObservationIgnored private var openRequest = UUID()

    init(shelf: LibraryShelf, window: UUID = UUID()) {
        self.shelf = shelf
        self.window = window
    }

    var busy: Bool { activity != nil }
    var canSwitch: Bool { !busy && !review.isActive && prompt == nil }
    var query: BrowserQuery { BrowserQuery(context, generation: session?.generation ?? 0) }
    var selection: [Reference] { context.basket.items }
    var focus: Reference? { context.focus }
    var activeSelection: [Reference] {
        if context.browsing.isSpatial {
            if context.listSelection.count <= 1 { return context.listSelection.first.map { [$0] } ?? [] }
            guard let atlasOrder, atlasOrder.mode == context.browsing else { return [] }
            return atlasOrder.sorted(context.listSelection)
        }
        if context.listSelection.count > 1 {
            return localOrder.filter(context.listSelection.contains)
        }
        return focus.map { [$0] } ?? []
    }

    func start(seed: WindowSeed? = nil, restoredWindow: UUID? = nil) async {
        guard !started, !busy else { return }
        window = restoredWindow ?? seed?.window ?? window
        activity = tr("Opening library…")
        defer {
            activity = nil
            started = true
            if let link = pendingLink { pendingLink = nil; receive(link) }
        }
        if let issue = shelf.startupIssue { notice = issue; return }
        do {
            let previous = restoredWindow ?? seed?.window ?? shelf.lastWindow
            if let previous, let saved = try await shelf.windows.load(window: previous),
               let copy = saved.copy, seed == nil || seed?.copy == copy {
                let library = try await shelf.reopen(copy)
                activate(library, restoring: saved)
            } else if let seed {
                let library = try await shelf.reopen(seed.copy)
                activate(library)
                if let focus = seed.focus { try await visit(focus, reason: tr("New window")) }
            } else if let location = shelf.locations.first {
                let library = try await shelf.reopen(location.id)
                activate(library)
            }
        } catch { notice = Notice(error) }
    }

    func activate(_ library: OpenLibrary, restoring saved: WindowContext? = nil) {
        guard !review.isActive else { notice = Notice(WorkspaceError.stale); return }
        openRequest = UUID()
        pinnedSource = nil
        playOnOpen = nil
        localOrder = []
        atlasOrder = nil
        atlasCommand = nil
        importFolderRequest = nil
        session = library
        var state = saved ?? WindowContext()
        state.copy = library.location.id
        context = state
        prompt = nil
        persistSoon()
    }

    func closeLibrary() {
        guard canSwitch else { return }
        persistSoon()
        session = nil
        atlasCommand = nil
        importFolderRequest = nil
        pinnedSource = nil
        context = WindowContext()
    }

    func create(sample: Bool = false) {
        guard canSwitch else { return }
        run(sample ? tr("Preparing example…") : tr("Creating library…")) { workspace in
            let name = sample ? tr("Example Library") : tr("My Library")
            let library = try await workspace.shelf.create(name: name, sample: sample)
            let journal = sample ? try await AtlasSample.organize(library.store) : nil
            workspace.activate(library)
            if let journal {
                var atlas = AtlasState()
                atlas.collapsed.insert(journal)
                workspace.context.atlas = atlas
            }
            if sample, let claim = try await library.store.list(kind: "claim", limit: 1).first {
                workspace.context.inspector = false
                workspace.context.pane = .outgoing
                try await workspace.visit(claim.ref, reason: tr("Example Library"), as: .library)
            }
        }
    }

    func reopen(_ token: UUID, following ref: Reference? = nil) {
        if let ref, token == session?.location.id {
            open(ref, reason: tr("Open link"))
            return
        }
        run(tr("Opening library…")) { workspace in
            let library = try await workspace.shelf.reopen(token)
            workspace.activate(library)
            if let ref { try await workspace.visit(ref, reason: tr("Open link")) }
        }
    }

    func restore(from archive: URL, password: String? = nil) async throws {
        let library = try await shelf.create(name: tr("Restored Library"), restoring: archive, password: password)
        activate(library)
    }

    func run(_ title: String, operation: @escaping @MainActor (Workspace) async throws -> Void) {
        guard activeTask == nil, !busy else { return }
        activity = title
        activeTask = Task { [weak self] in
            guard let self else { return }
            defer { activity = nil; activeTask = nil }
            do { try await operation(self) }
            catch is CancellationError { }
            catch { notice = Notice(error) }
        }
    }

    private func scheduleSave() {
        guard session != nil else { return }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            self?.persistSoon()
        }
    }

    func persistSoon() {
        guard session != nil else { return }
        let snapshot = context, id = window, revision = shelf.reserveSave()
        let storage = shelf.windows
        do { try shelf.remember(id) } catch { notice = Notice(error) }
        Task { [weak self] in
            do { try await storage.save(snapshot, window: id, revision: revision) }
            catch { self?.notice = Notice(error) }
        }
    }

    func resetAfterErasure() {
        openRequest = UUID()
        pinnedSource = nil
        playOnOpen = nil
        localOrder = []
        atlasOrder = nil
        atlasCommand = nil
        importFolderRequest = nil
        session?.atlasMemo.clear()
        var state = WindowContext()
        state.copy = session?.location.id
        context = state
        persistSoon()
    }

    func changeDestination(_ destination: Destination) {
        guard destination == .overview || context.destination != destination || !context.search.isEmpty else { return }
        openRequest = UUID()
        playOnOpen = nil
        let prior = context.focus
        let keep = context.browsing.isSpatial && destination.isSpatial
        context.destination = destination
        context.search = ""
        context.kind = nil
        if !keep {
            if destination.isSpatial, let prior, prior.fragment == nil {
                context.listSelection = [prior]
            } else {
                context.listSelection = []
            }
        }
    }

    /// A diagram represents current, whole records. Resolve the exact revision before navigating,
    /// then check that pin again when the diagram publishes its own snapshot.
    func locate(_ ref: Reference, in mode: Destination) async {
        guard mode.isSpatial, let library = session else { return }
        guard ref.fragment == nil else { notice = Notice(LibraryError.invalidAnchor); return }
        let request = UUID()
        openRequest = request
        let result = await library.store.resolve(ref)
        guard openRequest == request, session === library else { return }
        switch result {
        case .exact(let entry):
            guard Library.isAtlasKind(entry.kind) else { notice = Notice(LibraryError.invalidCommand); return }
            changeDestination(mode)
            atlasCommand = AtlasCommand(.locate(entry.ref))
        case .historical:
            notice = Notice(tr("Previous version"), tr("The diagrams show current versions. Your earlier reference is still open."))
        case .offline: notice = Notice(LibraryError.offline)
        case .deleted: notice = Notice(LibraryError.deleted)
        case .invalid: notice = Notice(LibraryError.invalidReference)
        case .wrongLibrary: notice = Notice(LibraryError.wrongLibrary)
        case .unavailable: notice = Notice(LibraryError.unavailable)
        }
    }

    /// Native diagrams receive resolved, owner-only, pinned entries from the active snapshot.
    /// Local selection is synchronous so a second click can never act on the just-deselected item.
    @discardableResult
    func selectAtlasItem(_ ref: Reference, extending: Bool) -> UUID? {
        guard let session, session.store.id == ref.library, ref.revision != nil, ref.fragment == nil,
              context.browsing.isSpatial else { return nil }
        openRequest = UUID()
        playOnOpen = nil
        var chosen = extending ? context.listSelection : []
        let primary: Reference?
        if extending && chosen.remove(ref) != nil {
            primary = atlasOrder?.sorted(chosen).first ?? chosen.min {
                $0.object.uuidString < $1.object.uuidString
            }
        } else {
            chosen.insert(ref)
            primary = ref
        }
        if let primary { context.navigate(to: primary, reason: context.browsing.title) }
        context.listSelection = chosen
        return primary?.object
    }

    /// Resolve against the active physical copy before pinning. A pasted URL never changes authority.
    func visit(_ ref: Reference, reason: String, as destination: Destination? = nil) async throws {
        guard let session else { throw WorkspaceError.missingLibrary }
        let request = UUID()
        if playOnOpen != ref { playOnOpen = nil }
        openRequest = request
        let resolved = await session.store.resolve(ref)
        guard self.session === session, openRequest == request else { return }
        switch resolved {
        case .exact(let excerpt), .historical(let excerpt):
            let reader = destination ?? (context.browsing.isSpatial || context.browsing == .control ? .library : nil)
            context.navigate(to: excerpt.ref, reason: reason, as: reader)
        case .offline: throw LibraryError.offline
        case .deleted: throw LibraryError.deleted
        case .wrongLibrary: throw LibraryError.wrongLibrary
        case .invalid: throw LibraryError.invalidReference
        case .unavailable: throw LibraryError.unavailable
        }
    }

    func open(_ ref: Reference, reason: String, as destination: Destination? = nil) {
        Task {
            do { try await visit(ref, reason: reason, as: destination) }
            catch { notice = Notice(error) }
        }
    }

    func proposeMigration(_ old: Reference) async throws {
        guard let session else { throw LibraryError.wrongLibrary }
        let candidates = try await session.store.migrationCandidates(for: old)
        guard self.session === session, canSwitch else { throw WorkspaceError.stale }
        guard !candidates.isEmpty else { throw LibraryError.wrongLibrary }
        prompt = Prompt(.migrated(candidates))
    }

    func receive(_ url: URL) {
        guard started else { pendingLink = url; return }
        guard canSwitch else { notice = Notice(WorkspaceError.stale); return }
        do {
            let ref = try Reference(url: url)
            let copies = shelf.copies(of: ref.library)
            if copies.count > 1 {
                prompt = Prompt(.chooseCopy(ref, copies.map(\.location.id)))
            } else if session?.store.id == ref.library {
                open(ref, reason: tr("Open link"))
            } else {
                Task {
                    do { try await proposeMigration(ref) }
                    catch { notice = Notice(error) }
                }
            }
        } catch { notice = Notice(error) }
    }

    func back() {
        openRequest = UUID()
        playOnOpen = nil
        if context.showsOverview, let current = context.navigation.current {
            context.restore(current)
            return
        }
        if let visit = context.navigation.back() { context.restore(visit) }
    }

    func forward(branch: Int? = nil) {
        openRequest = UUID()
        playOnOpen = nil
        if let visit = context.navigation.forward(branch: branch) { context.restore(visit) }
    }

    func collect(_ refs: [Reference]) {
        guard let store = session?.store else { return }
        for ref in refs where ref.library == store.id && ref.revision != nil {
            context.basket.add(ref)
        }
    }

    func requestReview(_ refs: [Reference]? = nil) {
        let inputs = refs ?? selection
        guard !inputs.isEmpty, !review.isActive else { return }
        prompt = Prompt(.handoff(inputs))
    }

    func label(for ref: Reference) async -> ReferenceLabel {
        do {
            guard let session else { throw WorkspaceError.missingLibrary }
            let record = try await session.store.read(ref)
            guard !record.content.deleted else { throw LibraryError.deleted }
            return ReferenceLabel(record, ref: ref)
        } catch {
            return ReferenceLabel(unavailable: error)
        }
    }
}
