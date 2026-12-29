import Foundation
import LifeCore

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

    public init(library: Library) {
        self.library = library
        // All writers race for the same single record on first use. A fork/merge
        // gets a different library identity and starts with only compiled tools.
        let hash = Array(digest(Data("\(Self.kind)/1/\(library.id)".utf8)))
        let key = [0..<8, 8..<12, 12..<16, 16..<20, 20..<32].map { String(hash[$0]) }.joined(separator: "-")
        self.catalogRef = Reference(library: library.id, object: UUID(uuidString: key)!)
    }

    private func decode(_ record: Record) throws -> Catalog {
        guard record.kind == Self.kind, record.space == .restricted, record.schema == 1,
              !record.content.deleted, let data = record.content.payload, data.count <= 8_388_608,
              let catalog = try? JSONDecoder().decode(Catalog.self, from: data),
              (try? catalog.definitions()) != nil else { throw ToolboxError.damagedCatalog }
        return catalog
    }

    private func snapshot() async throws -> (Record?, Catalog) {
        let record: Record
        do { record = try await library.read(catalogRef) }
        catch LibraryError.unavailable { return (nil, Catalog()) }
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
        await invalidate(id, except: catalog.entries[id]?.generation)
    }

    /// Capture the catalog revision, including the initial absence of a registry.
    /// The scheduler rechecks this under the same write lock as its result commit.
    public func checkpoint() async throws -> Reference? { try await snapshot().0?.ref }

    public func snapshotCatalog() async throws -> (ref: Reference?, tools: [ToolDefinition]) {
        let (record, state) = try await snapshot()
        return (record?.ref, try state.definitions())
    }

    /// Includes disabled tools so a trusted UI can display, review and re-enable them.
    public func catalog() async throws -> [ToolDefinition] { try await snapshot().1.definitions() }

    /// Negotiate the supported API and all required capabilities without installing.
    public func negotiate(_ data: Data, allowing capabilities: Set<ToolCapability>) throws -> ToolDefinition {
        let item = try ToolDefinition.decode(data)
        guard !item.isBuiltin, capabilities.isSuperset(of: item.capabilities) else {
            throw ToolboxError.permissionDenied
        }
        return item
    }

    @discardableResult
    public func install(_ data: Data, approving grants: Set<ToolCapability>) async throws -> ToolDefinition {
        let item = try negotiate(data, allowing: grants)
        let (old, state) = try await snapshot()
        var catalog = state
        let prior = state.entries[item.id]
        let version = String(item.version), hash = digest(data)
        var checksums = prior?.checksums ?? [:]
        if let checksum = checksums[version], checksum != hash { throw ToolboxError.versionConflict }
        if let prior {
            let current = try prior.definition()
            if item.version == current.version, !prior.removed { return current }
            let highest = checksums.keys.compactMap { Int($0) }.max() ?? current.version
            guard item.version >= highest else { throw ToolboxError.versionConflict }
        }
        checksums[version] = hash
        guard checksums.count <= 256, prior != nil || catalog.entries.count < 128 else { throw ToolboxError.quotaExceeded }
        let entry = Registration(manifest: data, enabled: true, removed: false, generation: UUID(), checksums: checksums)
        catalog.entries[item.id] = entry
        try await save(catalog, replacing: old, reason: prior == nil || prior?.removed == true ? "install" : "upgrade",
                       changed: item.id, original: data)
        return try entry.definition()
    }

    @discardableResult
    public func rollback(_ id: String, to version: Int, approving grants: Set<ToolCapability>) async throws -> ToolDefinition {
        let (old, state) = try await snapshot()
        guard let old, var entry = state.entries[id], !entry.removed,
              let checksum = entry.checksums[String(version)], version < (try entry.definition().version)
        else { throw ToolboxError.versionConflict }
        // The immutable record history retains the original bytes of earlier releases.
        for record in try await library.history(old.ref) {
            try Task.checkCancellation()
            guard record.content.original == checksum else { continue }
            let data = try await library.original(record.ref)
            let tool = try negotiate(data, allowing: grants)
            guard tool.id == id, tool.version == version else { throw ToolboxError.versionConflict }
            entry.manifest = data
            entry.enabled = true
            entry.generation = UUID()
            var catalog = state
            catalog.entries[id] = entry
            try await save(catalog, replacing: old, reason: "rollback", changed: id, original: data)
            return try entry.definition()
        }
        throw ToolboxError.versionConflict
    }

    public func disable(_ id: String) async throws {
        try await change(id, enabled: false, remove: false, grants: [])
    }

    public func enable(_ id: String, approving grants: Set<ToolCapability>) async throws {
        try await change(id, enabled: true, remove: false, grants: grants)
    }

    /// Uninstall affects the catalog only. No source, output or receipt is erased.
    public func uninstall(_ id: String) async throws {
        try await change(id, enabled: false, remove: true, grants: [])
    }

    private func change(_ id: String, enabled: Bool, remove: Bool, grants: Set<ToolCapability>) async throws {
        let (old, state) = try await snapshot()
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
                     validFor: TimeInterval = 600, expected: [ToolDefinition]? = nil) async throws -> ToolSession {
        let definitions = try await catalog().filter { tools.contains($0.id) }
        guard !tools.isEmpty, definitions.count == tools.count, definitions.allSatisfy(\.enabled)
        else { throw ToolboxError.permissionDenied }
        if let expected {
            guard expected.count == definitions.count, definitions.allSatisfy(expected.contains)
            else { throw ToolboxError.changed }
        }
        sessions.removeAll { $0.value == nil }
        guard sessions.count < 256 else { throw ToolboxError.quotaExceeded }
        let session = try ToolSession(registry: self, library: library, inputs: inputs, definitions: definitions,
                                      maxCalls: maxCalls, maxBytes: maxBytes, validFor: validFor)
        sessions.append(WeakSession(value: session))
        return session
    }

    func stillEnabled(_ expected: [ToolDefinition]) async throws -> Bool {
        let current = try await catalog()
        return expected.allSatisfy { $0.enabled && current.contains($0) }
    }

    public func revokeAll() async {
        let active = sessions.compactMap(\.value)
        sessions.removeAll()
        for session in active { await session.revoke() }
    }

    private func invalidate(_ id: String, except generation: UUID?) async {
        sessions.removeAll { $0.value == nil }
        for session in sessions.compactMap(\.value) {
            if let tool = session.definitions.first(where: { $0.id == id }), tool.generation != generation {
                await session.revoke()
            }
        }
    }
}
