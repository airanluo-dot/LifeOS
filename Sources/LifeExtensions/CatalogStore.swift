import Foundation
import LifeCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

struct Declaration: Codable, Sendable {
    let data: Data
    let checksum: String
    let manifest: ModuleManifest

    init(_ data: Data) throws {
        self.manifest = try ModuleManifest.decode(data)
        self.data = data
        self.checksum = digest(data)
    }

    private enum CodingKeys: CodingKey { case data, checksum }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(fields.decode(Data.self, forKey: .data))
        guard try fields.decode(String.self, forKey: .checksum) == checksum else {
            throw ModuleError.damagedCatalog
        }
    }
}

struct Activation: Codable, Sendable {
    var current: Declaration
    var previous: [Declaration] = []
    var enabled = true
    var epoch = UUID()

    var releases: [Declaration] { [current] + previous }

    func validate(id: String) throws {
        guard releases.count <= CatalogState.maxReleases,
              Set(releases.map { $0.manifest.version }).count == releases.count,
              releases.allSatisfy({ $0.manifest.id == id && $0.manifest.kind == current.manifest.kind }),
              releases.allSatisfy({ a in releases.allSatisfy { a.manifest.agreesWithSchema(of: $0.manifest) } })
        else { throw ModuleError.damagedCatalog }
    }

    mutating func activate(_ declaration: Declaration, approving grants: Set<Capability>) throws {
        let next = declaration.manifest
        let old = current.manifest
        guard enabled else { throw ModuleError.unavailable }
        guard old.kind == next.kind, old.id == next.id else { throw ModuleError.versionConflict }
        if let known = releases.first(where: { $0.manifest.version == next.version }) {
            guard known.checksum == declaration.checksum else { throw ModuleError.versionConflict }
        } else {
            guard releases.allSatisfy({
                $0.manifest.version < next.version && $0.manifest.schema <= next.schema
                    && $0.manifest.agreesWithSchema(of: next)
            })
            else { throw ModuleError.versionConflict }
        }
        guard next.capabilities.subtracting(old.capabilities).isSubset(of: grants) else {
            throw ModuleError.denied
        }
        guard declaration.checksum != current.checksum else { return }
        previous = Array(releases.filter { $0.checksum != declaration.checksum }
            .prefix(CatalogState.maxReleases - 1))
        current = declaration
        epoch = UUID()
    }
}

struct CatalogState: Codable, Sendable {
    static let maxReleases = 8
    static let maxModules = 32
    static let maxEntries = 512
    var format = 1
    var modules: [String: Activation] = [:]
    var audit: [ModuleAudit] = []

    func validate() throws {
        guard format == 1, modules.count <= Self.maxModules, audit.count <= Self.maxEntries
        else { throw ModuleError.damagedCatalog }
        for (id, installation) in modules { try installation.validate(id: id) }
    }
}

/// A local host preference file, kept outside library exports. One shared catalog
/// per app. Refuse stale writers (including a second process) instead of reverting
/// a disable or an uninstall made elsewhere.
struct CatalogStore: Sendable {
    private let url: URL
    private var prior: Data?

    init(at url: URL) throws {
        guard url.isFileURL else { throw ModuleError.damagedCatalog }
        self.url = url
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        prior = try read()
    }

    func load() throws -> CatalogState {
        guard let prior else { return CatalogState() }
        guard let value = try? JSONDecoder().decode(CatalogState.self, from: prior) else {
            throw ModuleError.damagedCatalog
        }
        try value.validate()
        return value
    }

    func checkCurrent() throws {
        guard try read() == prior else { throw ModuleError.staleCatalog }
    }

    /// Audit-only updates and unrelated module installs must not cancel a
    /// pending transaction. A change of this module's epoch must cancel it.
    func checkEpoch(of id: String, is epoch: UUID) throws {
        let bytes = try read()
        if bytes == prior { return }
        guard let bytes, let latest = try? JSONDecoder().decode(CatalogState.self, from: bytes),
              latest.format == 1, let activation = latest.modules[id],
              activation.enabled, activation.epoch == epoch
        else { throw ModuleError.stalePreview }
    }

    private func read() throws -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw ModuleError.damagedCatalog
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        let limit = 16 * 1_024 * 1_024
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0, info.st_size <= limit else { throw ModuleError.damagedCatalog }
        var result = Data()
        while let chunk = try file.read(upToCount: 1_048_576), !chunk.isEmpty {
            result.append(chunk)
            guard result.count <= limit else { throw ModuleError.damagedCatalog }
        }
        guard result.count == info.st_size else { throw ModuleError.damagedCatalog }
        return result
    }

    mutating func save(_ next: CatalogState) throws {
        let lock = open(url.appendingPathExtension("lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw ModuleError.damagedCatalog }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw ModuleError.staleCatalog }
        defer { flock(lock, LOCK_UN) }
        try checkCurrent()
        let data = try JSONEncoder().encode(next)
        guard data.count <= 16 * 1_024 * 1_024 else { throw ModuleError.quota }
        try data.write(to: url, options: .atomic)
        prior = data
    }
}
