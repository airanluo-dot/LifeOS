import Foundation
import LifeCore
import Synchronization

/// LifeCore calls this guard synchronously just before committing. An actor
/// hop alone would let a disabled module finish a queued write.
private final class ActiveEpochs: Sendable {
    private let values = Mutex<[String: UUID]>([:])

    func update(_ state: CatalogState) {
        values.withLock { $0 = state.modules.filter { $0.value.enabled }.mapValues(\.epoch) }
    }

    func check(_ id: String, _ epoch: UUID) throws {
        guard values.withLock({ $0[id] == epoch }) else { throw ModuleError.stalePreview }
    }
}

public struct InstalledModule: Sendable, Identifiable {
    public var id: String { manifest.id }
    public let manifest: ModuleManifest
    public let enabled: Bool
    public let releases: [ModuleManifest]
}

/// Host-only audit, deliberately without the document title, text, or file path.
public struct ModuleAudit: Codable, Sendable, Identifiable {
    public enum Action: String, Codable, Sendable {
        case install, rollback, enable, disable, uninstall, readSelection, exportOriginal, observeChanges
    }

    public let id: UUID
    public let date: Date
    public let module: String
    public let version: Int?
    public let action: Action
    public let allowed: Bool
}

/// The extension boundary is a JSON file. Only trusted host code instantiates
/// this actor, supplies grants and calls LifeCore. No plugin gets a Library.
public actor ExtensionCatalog {
    private let epochs = ActiveEpochs()
    private var store: CatalogStore?
    private var state: CatalogState

    public init() {
        state = CatalogState()
    }

    public init(at url: URL) throws {
        let store = try CatalogStore(at: url)
        self.state = try store.load()
        self.store = store
        epochs.update(state)
    }

    public func installed() -> [InstalledModule] {
        state.modules.values.map {
            InstalledModule(manifest: $0.current.manifest, enabled: $0.enabled,
                            releases: $0.releases.map(\.manifest).sorted { $0.version > $1.version })
        }.sorted { $0.id < $1.id }
    }

    public func audit() -> [ModuleAudit] { state.audit }

    public func install(_ data: Data, approving grants: Set<Capability> = []) throws {
        let declaration = try Declaration(data)
        let manifest = declaration.manifest
        try mutate(manifest.id, .install, version: manifest.version) { modules in
            if var installed = modules[manifest.id] {
                try installed.activate(declaration, approving: grants)
                modules[manifest.id] = installed
            } else {
                guard modules.count < CatalogState.maxModules else { throw ModuleError.quota }
                guard manifest.capabilities.isSubset(of: grants) else { throw ModuleError.denied }
                modules[manifest.id] = Activation(current: declaration)
            }
        }
    }

    public func rollback(_ id: String, to version: Int, approving grants: Set<Capability> = []) throws {
        try mutate(id, .rollback, version: version) { modules in
            guard var installed = modules[id], version < installed.current.manifest.version,
                  let target = installed.previous.first(where: { $0.manifest.version == version })
            else { throw ModuleError.versionConflict }
            try installed.activate(target, approving: grants)
            modules[id] = installed
        }
    }

    public func disable(_ id: String) throws {
        try mutate(id, .disable) { modules in
            guard var installed = modules[id] else { throw ModuleError.unavailable }
            installed.enabled = false
            installed.epoch = UUID()
            modules[id] = installed
        }
    }

    public func enable(_ id: String, approving grants: Set<Capability> = []) throws {
        try mutate(id, .enable) { modules in
            guard var installed = modules[id] else { throw ModuleError.unavailable }
            guard installed.current.manifest.capabilities.isSubset(of: grants) else {
                throw ModuleError.denied
            }
            installed.enabled = true
            installed.epoch = UUID()
            modules[id] = installed
        }
    }

    public func uninstall(_ id: String) throws {
        try mutate(id, .uninstall) { modules in
            guard modules.removeValue(forKey: id) != nil else { throw ModuleError.unavailable }
        }
    }

    func grant(_ module: String, _ capability: Capability, epoch: UUID? = nil) throws -> Activation {
        try Task.checkCancellation()
        try store?.checkCurrent()
        guard let installation = state.modules[module], installation.enabled else {
            throw ModuleError.unavailable
        }
        if let epoch, installation.epoch != epoch { throw ModuleError.stalePreview }
        guard installation.current.manifest.capabilities.contains(capability) else {
            throw ModuleError.denied
        }
        return installation
    }

    func writeGuard(_ id: String, _ epoch: UUID) -> @Sendable () throws -> Void {
        { [epochs, store] in
            try Task.checkCancellation()
            try store?.checkEpoch(of: id, is: epoch)
            try epochs.check(id, epoch)
        }
    }

    func recordAccess(_ module: String, _ action: ModuleAudit.Action, allowed: Bool) throws {
        guard let installation = state.modules[module] else { return }
        try append(state, module, installation.current.manifest.version, action, allowed)
    }

    private func mutate(
        _ id: String, _ action: ModuleAudit.Action, version: Int? = nil,
        _ operation: (inout [String: Activation]) throws -> Void
    ) throws {
        try Task.checkCancellation()
        var next = state
        let targetVersion = version ?? next.modules[id]?.current.manifest.version
        do {
            try operation(&next.modules)
        } catch {
            if action == .install || state.modules[id] != nil {
                try append(state, id, targetVersion, action, false)
            }
            throw error
        }
        try append(next, id, targetVersion, action, true)
    }

    private func append(
        _ candidate: CatalogState, _ module: String, _ version: Int?,
        _ action: ModuleAudit.Action, _ allowed: Bool
    ) throws {
        var next = candidate
        if next.audit.count == CatalogState.maxEntries { next.audit.removeFirst() }
        next.audit.append(ModuleAudit(id: UUID(), date: Date(), module: module, version: version,
                                      action: action, allowed: allowed))
        try store?.save(next)
        epochs.update(next)
        state = next
    }
}
