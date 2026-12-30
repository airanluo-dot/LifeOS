import Foundation
import LifeCore

/// Instantaneous counters for this host. Durable run totals belong to the
/// scheduler's receipts and are never reconstructed from open sessions.
public struct ToolRuntimeStatus: Identifiable, Equatable, Sendable {
    public let definition: ToolDefinition
    public var id: String { definition.id }
    public let openSessions: Int
    public let activeRequests: Int
}

/// A host can keep the precise catalog it displayed until the user responds.
/// The token distinguishes an empty catalog from “no precondition” and rejects
/// a grant from another open copy, even if both have the same library UUID.
public struct ToolCatalogSnapshot: Sendable {
    public let ref: Reference?
    public let tools: [ToolDefinition]
    fileprivate let library: Library
}

/// One per physical library, with cross-window/cross-process compare-and-swap in
/// the existing Library. An active session is an in-memory grant, never a record.
public actor ToolRegistry {
    public static let builtins = ScopedReadTool.allCases.map(ToolDefinition.builtin)
    private static let kind = "org.lifeos.tool-registry"
    private let library: Library
    public nonisolated let catalogRef: Reference

    private struct Registration: Codable, Sendable {
        var manifest: Data
        var enabled: Bool
        var removed: Bool
        var generation: UUID
        var checksums: [String: String]

        func definition() throws -> ToolDefinition {
            let item = try ToolDefinition.decode(manifest)
            guard checksums[String(item.version)] == digest(manifest), checksums.count <= 256,
                  !removed || (!enabled && !item.isBuiltin) else { throw ToolboxError.damagedCatalog }
            return item.registered(enabled: enabled, generation: generation)
        }
    }

    private struct Catalog: Codable, Sendable {
        var schema = 1
        var entries = [String: Registration]()

        func definitions() throws -> [ToolDefinition] {
            guard schema == 1, entries.count <= 128 else { throw ToolboxError.damagedCatalog }
            var values = Self.defaults
            for (key, row) in entries {
                let item = try row.definition()
                guard key == item.id else { throw ToolboxError.damagedCatalog }
                if !row.removed { values[key] = item }
            }
            let extensions = values.values.filter { !$0.isBuiltin }.sorted { $0.id < $1.id }
            guard extensions.count <= 32 else { throw ToolboxError.quotaExceeded }
            return ToolRegistry.builtins.compactMap { values[$0.id] } + extensions
        }

        static let defaults = Dictionary(uniqueKeysWithValues: ToolRegistry.builtins.map { ($0.id, $0) })
    }

    private struct WeakSession {
        weak var value: ToolSession?
    }

    private var sessions = [WeakSession]()
    private var generation = UUID()

    public init(library: Library) {
        self.library = library
        // All writers race for the same single record on first use. A fork/merge
        // gets a different library identity and starts with only compiled tools.
        let hash = Array(digest(Data("\(Self.kind)/1/\(library.id)".utf8)))
        let key = [0..<8, 8..<12, 12..<16, 16..<20, 20..<32].map { String(hash[$0]) }.joined(separator: "-")
        self.catalogRef = Reference(library: library.id, object: UUID(uuidString: key)!)
    }

    public nonisolated func belongs(to library: Library) -> Bool { self.library === library }

    private func decode(_ record: Record) throws -> Catalog {
        guard record.kind == Self.kind, record.space == .restricted, record.schema == 1,
              !record.content.deleted, let data = record.content.payload, data.count <= 8_388_608,
              let catalog = try? JSONDecoder().decode(Catalog.self, from: data),
              (try? catalog.definitions()) != nil else { throw ToolboxError.damagedCatalog }
        return catalog
    }

    private func snapshot(_ reviewed: ToolCatalogSnapshot? = nil) async throws -> (Record?, Catalog) {
        let record: Record
        do { record = try await library.read(catalogRef) }
        catch LibraryError.unavailable {
            if let reviewed, reviewed.library !== library || reviewed.ref != nil { throw ToolboxError.changed }
            // A purge leaves an erasure marker. Only a genuinely unused object
            // can authorize the initial built-ins. Otherwise a pre-installation
            // session could outlive disable + erase by another process.
            do { try await library.checkConstraints(CommitConstraints(absent: [catalogRef.object])) }
            catch LibraryError.conflict { throw ToolboxError.changed }
            return (nil, Catalog())
        }
        if let reviewed, reviewed.library !== library || reviewed.ref != record.ref { throw ToolboxError.changed }
        return (record, try decode(record))
    }

    private func save(_ catalog: Catalog, replacing old: Record?, reason: String,
                      changed id: String, original: Data? = nil) async throws {
        let values = try catalog.definitions()
        let data = try JSONEncoder().encode(catalog)
        guard data.count <= 8_388_608 else { throw ToolboxError.quotaExceeded }
        var content = old?.content ?? Content(title: "LifeOS · Tool registry")
        content.text = values.map { "\($0.id) · v\($0.version) · \($0.enabled ? "enabled" : "disabled")" }
            .joined(separator: "\n")
        content.payload = data
        content.original = original.map(digest)
        content.fields["tool"] = id
        content.fields["action"] = reason
        let change: Change = if let old { .revise(base: old.ref, content: content) }
            else { .create(id: catalogRef.object, kind: Self.kind, space: .restricted, content: content) }
        try await library.commit([change], originals: original.map { [$0] } ?? [], reason: "tool." + reason,
                                 beforeCommit: { try Task.checkCancellation() })
        await invalidate(previous: old?.ref)
    }

    /// Capture the catalog revision, including the initial absence of a registry.
    /// The scheduler rechecks this under the same write lock as its result commit.
    public func checkpoint() async throws -> Reference? { try await snapshot().0?.ref }

    public func snapshotCatalog() async throws -> ToolCatalogSnapshot {
        let (record, state) = try await snapshot()
        return ToolCatalogSnapshot(ref: record?.ref, tools: try state.definitions(), library: library)
    }

    /// Includes disabled tools so a trusted UI can display, review and re-enable them.
    public func catalog() async throws -> [ToolDefinition] { try await snapshot().1.definitions() }

    public func runtime() async throws -> [ToolRuntimeStatus] {
        sessions.removeAll { $0.value == nil }
        var opened = [String: Int](), active = [String: Int]()
        let snapshot = try await snapshotCatalog()
        let definitions = snapshot.tools
        for session in sessions.compactMap(\.value) {
            let usage = await session.usage
            guard !usage.closed, session.catalog == snapshot.ref,
                  session.definitions.allSatisfy(definitions.contains) else { continue }
            for item in session.definitions { opened[item.id, default: 0] += 1 }
            for id in usage.activeTools { active[id, default: 0] += 1 }
        }
        return definitions.map {
            ToolRuntimeStatus(definition: $0, openSessions: opened[$0.id, default: 0],
                              activeRequests: active[$0.id, default: 0])
        }
    }

    /// Negotiate the supported API and all required capabilities without installing.
    public func negotiate(_ data: Data, allowing capabilities: Set<ToolCapability>) throws -> ToolDefinition {
        let item = try ToolDefinition.decode(data)
        guard !item.isBuiltin, capabilities.isSuperset(of: item.capabilities) else {
            throw ToolboxError.permissionDenied
        }
        return item
    }

    @discardableResult
    public func install(_ data: Data, approving grants: Set<ToolCapability>,
                        reviewed: ToolCatalogSnapshot? = nil) async throws -> ToolDefinition {
        let item = try negotiate(data, allowing: grants)
        let (old, state) = try await snapshot(reviewed)
        var catalog = state
        let prior = state.entries[item.id]
        let version = String(item.version), hash = digest(data)
        var checksums = prior?.checksums ?? [:]
        if let checksum = checksums[version], checksum != hash { throw ToolboxError.versionConflict }
        if let prior {
            let current = try prior.definition()
            if item.version == current.version, !prior.removed { return current }
            let highest = checksums.keys.compactMap { Int($0) }.max() ?? current.version
            guard item.version >= highest || (prior.removed && checksums[version] == hash)
            else { throw ToolboxError.versionConflict }
        }
        checksums[version] = hash
        guard checksums.count <= 256, prior != nil || catalog.entries.count < 128 else { throw ToolboxError.quotaExceeded }
        let entry = Registration(manifest: data, enabled: true, removed: false, generation: UUID(), checksums: checksums)
        catalog.entries[item.id] = entry
        try await save(catalog, replacing: old, reason: prior == nil || prior?.removed == true ? "install" : "upgrade",
                       changed: item.id, original: data)
        return try entry.definition()
    }

    private func historical(_ id: String, version: Int, checksum: String) async throws -> ToolDefinition {
        try Task.checkCancellation()
        guard let ref = try await library.duplicates(of: checksum).first(where: { $0.object == catalogRef.object })
        else { throw ToolboxError.versionConflict }
        let data = try await library.original(ref)
        let tool = try ToolDefinition.decode(data)
        guard !tool.isBuiltin, tool.id == id, tool.version == version else { throw ToolboxError.versionConflict }
        return tool
    }

    /// Load digested original manifests for review. Reading past versions never
    /// activates an extension or brings back a capability grant.
    public func previousReleases(_ id: String, reviewed: ToolCatalogSnapshot) async throws -> [ToolDefinition] {
        let (_, state) = try await snapshot(reviewed)
        guard let item = reviewed.tools.first(where: { $0.id == id }), !item.isBuiltin,
              let entry = state.entries[id], !entry.removed else { throw ToolboxError.unavailable }
        var releases = [ToolDefinition]()
        for (raw, checksum) in entry.checksums {
            guard let version = Int(raw), (1...1_000_000).contains(version), String(version) == raw
            else { throw ToolboxError.damagedCatalog }
            guard version < item.version else { continue }
            releases.append(try await historical(id, version: version, checksum: checksum))
        }
        return releases.sorted { $0.version > $1.version }
    }

    @discardableResult
    public func rollback(_ id: String, to version: Int, approving grants: Set<ToolCapability>,
                         reviewed: ToolCatalogSnapshot? = nil) async throws -> ToolDefinition {
        let (old, state) = try await snapshot(reviewed)
        guard let old, var entry = state.entries[id], !entry.removed,
              let checksum = entry.checksums[String(version)], version < (try entry.definition().version)
        else { throw ToolboxError.versionConflict }
        let tool = try await historical(id, version: version, checksum: checksum)
        guard grants.isSuperset(of: tool.capabilities) else { throw ToolboxError.permissionDenied }
        entry.manifest = try tool.manifest()
        entry.enabled = true
        entry.generation = UUID()
        var catalog = state
        catalog.entries[id] = entry
        try await save(catalog, replacing: old, reason: "rollback", changed: id, original: entry.manifest)
        return try entry.definition()
    }

    public func disable(_ id: String, reviewed: ToolCatalogSnapshot? = nil) async throws {
        try await change(id, enabled: false, remove: false, grants: [], reviewed: reviewed)
    }

    public func enable(_ id: String, approving grants: Set<ToolCapability>,
                       reviewed: ToolCatalogSnapshot? = nil) async throws {
        try await change(id, enabled: true, remove: false, grants: grants, reviewed: reviewed)
    }

    /// Uninstall affects the catalog only. No source, output or receipt is erased.
    public func uninstall(_ id: String, reviewed: ToolCatalogSnapshot? = nil) async throws {
        try await change(id, enabled: false, remove: true, grants: [], reviewed: reviewed)
    }

    private func change(_ id: String, enabled: Bool, remove: Bool, grants: Set<ToolCapability>,
                        reviewed: ToolCatalogSnapshot?) async throws {
        let (old, state) = try await snapshot(reviewed)
        guard let item = try state.definitions().first(where: { $0.id == id }),
              !(remove && item.isBuiltin), !enabled || grants.isSuperset(of: item.capabilities)
        else { throw ToolboxError.permissionDenied }
        if !remove && enabled == item.enabled { return }
        let data = try item.manifest()
        let checksums = state.entries[id]?.checksums ?? [String(item.version): digest(data)]
        var catalog = state
        catalog.entries[id] = Registration(manifest: data, enabled: enabled, removed: remove,
                                           generation: UUID(), checksums: checksums)
        try await save(catalog, replacing: old, reason: remove ? "uninstall" : (enabled ? "enable" : "disable"), changed: id)
    }

    /// A named tool must still be installed and exactly match the definition reviewed
    /// by the user. Extra tools are not inherited from the catalog or from MCP metadata.
    public func open(inputs: [Reference], tools: Set<String>, maxCalls: Int = 64, maxBytes: Int = 1_048_576,
                     validFor: TimeInterval = 600, expected: [ToolDefinition]? = nil,
                     reviewed: ToolCatalogSnapshot? = nil) async throws -> ToolSession {
        let epoch = generation
        let (record, state) = try await snapshot(reviewed)
        let definitions = try state.definitions().filter { tools.contains($0.id) }
        guard epoch == generation else { throw ToolboxError.revoked }
        try Task.checkCancellation()
        guard !tools.isEmpty, definitions.count == tools.count, definitions.allSatisfy(\.enabled)
        else { throw ToolboxError.permissionDenied }
        if let expected {
            guard expected.count == definitions.count, definitions.allSatisfy(expected.contains)
            else { throw ToolboxError.changed }
        }
        sessions.removeAll { $0.value == nil }
        guard sessions.count < 256 else { throw ToolboxError.quotaExceeded }
        let session = try ToolSession(registry: self, generation: epoch, catalog: record?.ref, library: library,
                                      inputs: inputs, definitions: definitions,
                                      maxCalls: maxCalls, maxBytes: maxBytes, validFor: validFor)
        sessions.append(WeakSession(value: session))
        return session
    }

    func stillEnabled(_ expected: [ToolDefinition], generation epoch: UUID, catalog: Reference?) async throws -> Bool {
        let current = try await snapshotCatalog()
        // Restoring earlier catalog bytes creates a new revision. An out-of-process
        // session that did not observe an intervening revocation stays invalid.
        guard epoch == generation, current.ref == catalog else { return false }
        return expected.allSatisfy { $0.enabled && current.tools.contains($0) }
    }

    public func revokeAll() async {
        generation = UUID()
        let active = sessions.compactMap(\.value)
        sessions.removeAll()
        await withTaskGroup(of: Void.self) { group in
            for session in active { group.addTask { await session.revoke() } }
        }
    }

    private func invalidate(previous: Reference?) async {
        sessions.removeAll { $0.value == nil }
        for session in sessions.compactMap(\.value) where session.catalog == previous {
            await session.revoke()
        }
    }
}
