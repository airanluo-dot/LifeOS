import Foundation
import LifeAgent
import LifeCore
import Observation

/// A view of one physical copy. Approvals and frozen files stay in the window
/// that requested them. No approval or directory access is stored by this model.
@MainActor
@Observable
public final class ControlResources {
    private let library: Library
    private let registry: ToolRegistry
    @ObservationIgnored private var knowledge: KnowledgeBase
    @ObservationIgnored private var readings = [UUID: Task<KnowledgePreview, Error>]()
    private(set) var knowledgeEpoch = UUID()

    public private(set) var tools: [ToolDefinition] = []
    public private(set) var runtime: [ToolRuntimeStatus] = []
    public private(set) var bindings: [KnowledgeBinding] = []
    @ObservationIgnored private var toolRead = 0
    @ObservationIgnored private var sourceRead = 0

    public init(library: Library, registry: ToolRegistry) {
        self.library = library
        self.registry = registry
        self.knowledge = KnowledgeBase(library: library)
    }

    /// Called once for a shared session on suspension or final window close.
    /// Closing an individual pane cancels only that pane's work.
    public func suspend() {
        knowledge.close()
        for task in readings.values { task.cancel() }
        readings.removeAll()
        sourceRead &+= 1
        knowledge = KnowledgeBase(library: library)
        knowledgeEpoch = UUID()
    }

    public func reload() async throws {
        try await refreshTools()
        try await refreshBindings()
    }

    func refreshTools() async throws {
        guard registry.belongs(to: library) else { throw LibraryError.wrongLibrary }
        toolRead &+= 1
        let token = toolRead
        let status = try await registry.runtime()
        try Task.checkCancellation()
        guard token == toolRead else { return }
        let catalog = status.map(\.definition)
        if runtime != status { runtime = status }
        if tools != catalog { tools = catalog }
    }

    func refreshBindings() async throws {
        sourceRead &+= 1
        let token = sourceRead
        let service = knowledge
        let current: [KnowledgeBinding]
        do { current = try await service.bindings() }
        catch where service !== knowledge { throw CancellationError() }
        try Task.checkCancellation()
        if token == sourceRead, bindings != current { bindings = current }
    }

    private func catalog(_ item: ToolDefinition? = nil) async throws -> ToolCatalogSnapshot {
        guard registry.belongs(to: library) else { throw LibraryError.wrongLibrary }
        let value = try await registry.snapshotCatalog()
        if let item, !value.tools.contains(item) { throw ToolboxError.changed }
        return value
    }

    func inspect(manifest data: Data) async throws -> ControlToolChange {
        let snapshot = try await catalog()
        let proposed = try await registry.negotiate(data, allowing: Set(ToolCapability.allCases))
        let existing = snapshot.tools.first { $0.id == proposed.id }
        if let existing, existing.version == proposed.version {
            guard try existing.manifest() == data else { throw ToolboxError.versionConflict }
            guard !existing.enabled else { throw ToolboxError.versionConflict }
            return ControlToolChange(action: .enable, item: existing, snapshot: snapshot)
        }
        if let existing, existing.version > proposed.version { throw ToolboxError.versionConflict }
        return ControlToolChange(action: .install, item: proposed, snapshot: snapshot)
    }

    func inspect(_ item: ToolDefinition, removing: Bool = false) async throws -> ControlToolChange {
        guard !removing || !item.isBuiltin else { throw ToolboxError.permissionDenied }
        let snapshot = try await catalog(item)
        return ControlToolChange(action: removing ? .uninstall : item.enabled ? .disable : .enable,
                                 item: item, snapshot: snapshot)
    }

    func releases(of item: ToolDefinition) async throws -> [ControlToolChange] {
        let snapshot = try await catalog(item)
        let versions = try await registry.previousReleases(item.id, reviewed: snapshot)
        return versions.map { ControlToolChange(action: .rollback, item: $0, snapshot: snapshot) }
    }

    func apply(_ change: ControlToolChange, approved: Set<ToolCapability>) async throws {
        guard registry.belongs(to: library) else { throw LibraryError.wrongLibrary }
        guard approved == change.required else { throw ToolboxError.permissionDenied }
        try Task.checkCancellation()
        let tool = change.item
        switch change.action {
        case .install:
            try await registry.install(tool.manifest(), approving: approved, reviewed: change.snapshot)
        case .rollback:
            try await registry.rollback(tool.id, to: tool.version, approving: approved, reviewed: change.snapshot)
        case .enable:
            try await registry.enable(tool.id, approving: approved, reviewed: change.snapshot)
        case .disable:
            try await registry.disable(tool.id, reviewed: change.snapshot)
        case .uninstall:
            try await registry.uninstall(tool.id, reviewed: change.snapshot)
        }
    }

    func stage(directory: URL, name: String, space: Space,
               updating: KnowledgeBinding? = nil) async throws -> KnowledgePreview {
        try await read { service in
            try await service.preview(directory: directory, name: name, space: space, updating: updating?.ref)
        }
    }

    private func read(_ action: @escaping @MainActor (KnowledgeBase) async throws -> KnowledgePreview)
        async throws -> KnowledgePreview {
        try Task.checkCancellation()
        let id = UUID(), service = knowledge
        let task = Task {
            try Task.checkCancellation()
            return try await action(service)
        }
        readings[id] = task
        defer { readings[id] = nil }
        let preview = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: { task.cancel() }
        guard service === knowledge, !Task.isCancelled else {
            preview.revoke()
            throw CancellationError()
        }
        return preview
    }

    func review(github: GitHubSource, name: String, space: Space,
                updating: KnowledgeBinding? = nil) throws -> ControlRepositoryReview {
        try github.validate()
        if let updating {
            guard bindings.contains(updating), updating.github == github,
                  updating.name == name, updating.space == space else { throw KnowledgeError.stalePreview }
        }
        return ControlRepositoryReview(owner: self, library: library, source: github, name: name, space: space,
                                       updating: updating?.ref)
    }

    /// The sole action that can initiate network access. It consumes a request
    /// before suspension and validates this same request before each GET.
    func approveOnce(_ review: ControlRepositoryReview) async throws -> KnowledgePreview {
        guard review.owner === self else { throw KnowledgeError.stalePreview }
        try review.begin(in: library)
        defer { review.revoke() }
        let result = try await read { service in
            try await service.preview(github: review.source, name: review.name, space: review.space,
                                      updating: review.updating) { try await review.check() }
        }
        do { try review.check() }
        catch {
            result.revoke()
            throw error
        }
        return result
    }

    func previous(_ item: KnowledgeItem) async throws -> Record? {
        guard let ref = item.previous, ref.revision != nil else { return nil }
        return try await library.read(ref)
    }

    func importSelected(_ ids: Set<UUID>, from preview: KnowledgePreview) async throws -> KnowledgeSync {
        try await knowledge.commit(preview, selected: ids)
    }

    func detach(_ binding: KnowledgeBinding) async throws {
        try await knowledge.detach(binding.ref)
    }
}

struct ControlToolChange: Identifiable, Sendable {
    enum Action: Sendable { case install, enable, disable, uninstall, rollback }

    let id = UUID()
    let action: Action
    let item: ToolDefinition
    fileprivate let snapshot: ToolCatalogSnapshot

    var current: ToolDefinition? { snapshot.tools.first { $0.id == item.id } }
    var required: Set<ToolCapability> {
        switch action {
        case .disable, .uninstall: []
        case .install, .enable, .rollback: Set(item.capabilities)
        }
    }
}

/// Immutable endpoint and destination, with a single-use, revocable lifetime.
/// This is deliberately a window value, with no Codable or restoration path.
@MainActor
final class ControlRepositoryReview {
    private enum State { case pending, active, revoked }
    fileprivate private(set) weak var owner: ControlResources?
    private let epoch: UUID
    private let library: Library
    let source: GitHubSource
    let name: String
    let space: Space
    let updating: Reference?
    let expires = Date.now.addingTimeInterval(600)
    private let deadline = ContinuousClock.now.advanced(by: .seconds(600))
    private var state = State.pending

    fileprivate init(owner: ControlResources, library: Library, source: GitHubSource,
                     name: String, space: Space, updating: Reference?) {
        self.owner = owner
        self.epoch = owner.knowledgeEpoch
        self.library = library
        self.source = source
        self.name = name
        self.space = space
        self.updating = updating
    }

    func begin(in library: Library) throws {
        guard state == .pending, self.library === library else { throw KnowledgeError.stalePreview }
        state = .active
        try check()
    }

    func check() throws {
        try Task.checkCancellation()
        guard owner?.knowledgeEpoch == epoch, state == .active, Date.now < expires, ContinuousClock.now < deadline
        else { throw KnowledgeError.stalePreview }
    }

    func revoke() { state = .revoked }
}
