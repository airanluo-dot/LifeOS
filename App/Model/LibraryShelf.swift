import Foundation
import LifeCore
import LifeExtensions
import Observation

/// The token distinguishes this physical copy from another restore with the same logical library UUID.
struct LibraryLocation: Codable, Hashable, Identifiable, Sendable {
    let id: UUID
    let libraryID: UUID
    let name: String
    let sample: Bool
    let bookmark: Data?
}

struct WindowSeed: Hashable, Codable, Sendable {
    let window: UUID
    let copy: UUID
    let focus: Reference?

    init(copy: UUID, focus: Reference? = nil) {
        self.window = UUID()
        self.copy = copy
        self.focus = focus
    }
}

private final class FolderAccess: Sendable {
    let url: URL
    let scoped: Bool

    init(_ url: URL) {
        self.url = url
        #if os(macOS)
        self.scoped = url.startAccessingSecurityScopedResource()
        #else
        self.scoped = false
        #endif
    }

    deinit {
        #if os(macOS)
        if scoped { url.stopAccessingSecurityScopedResource() }
        #endif
    }
}

@MainActor
@Observable
final class OpenLibrary {
    let location: LibraryLocation
    let store: Library
    var generation = 0
    var liveRuns = Set<UUID>()
    let reminder = ReviewReminder()
    let control: ControlSession
    let atlasMemo = AtlasMemo()
    private let folder: FolderAccess

    var url: URL { folder.url }

    fileprivate init(location: LibraryLocation, store: Library, folder: FolderAccess) {
        self.location = location
        self.store = store
        self.control = ControlSession(library: store, credentialScope: location.id)
        self.folder = folder
    }

    func changed() {
        atlasMemo.clear()
        generation &+= 1
    }
}

private final class WeakLibrary {
    weak var value: OpenLibrary?
    init(_ value: OpenLibrary) { self.value = value }
}

/// Window state is stored outside the portable archive. A system file bookmark is never a LifeOS link.
actor WindowStore {
    private let root: URL
    private var lastSave: [UUID: UInt64] = [:]

    init(root: URL) { self.root = root }

    private func file(_ id: UUID) -> URL {
        root.appendingPathComponent(id.uuidString).appendingPathExtension("json")
    }

    func save(_ state: WindowContext, window: UUID, revision: UInt64) throws {
        guard revision > lastSave[window, default: 0] else { return }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let bytes = try JSONEncoder().encode(state)
        try bytes.write(to: file(window), options: .atomic)
        lastSave[window] = revision
    }

    func load(window: UUID) throws -> WindowContext? {
        let url = file(window)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(WindowContext.self, from: Data(contentsOf: url))
    }
}

@MainActor
@Observable
final class LibraryShelf {
    private static let storeName = "Library.sqlite"
    private let root: URL
    private let catalogURL: URL
    let windows: WindowStore
    let extensions: ExtensionCatalog?
    private(set) var extensionIssue: String?
    private(set) var locations: [LibraryLocation] = []
    private(set) var startupIssue: Notice?
    private var open: [UUID: WeakLibrary] = [:]
    var openControlSessions: [ControlSession] { open.values.compactMap { $0.value?.control } }
    private var nextSave: UInt64 = 0
    var extensionGeneration = 0

    init(root: URL? = nil) {
        let root = root ?? (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support"))
            .appendingPathComponent("LifeOS", isDirectory: true)
        self.root = root
        self.catalogURL = root.appendingPathComponent("Libraries.json")
        self.windows = WindowStore(root: root.appendingPathComponent("Windows", isDirectory: true))
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
            extensions = try ExtensionCatalog(at: root.appendingPathComponent("Extensions.json"))
        } catch {
            extensions = nil
            extensionIssue = userMessage(error)
        }
        do {
            if fileManager.fileExists(atPath: catalogURL.path) {
                locations = try JSONDecoder().decode([LibraryLocation].self, from: Data(contentsOf: catalogURL))
            }
        } catch {
            startupIssue = Notice(error)
        }
    }

    func reserveSave() -> UInt64 {
        nextSave &+= 1
        return nextSave
    }

    var lastWindow: UUID? {
        guard let data = try? String(contentsOf: root.appendingPathComponent("LastWindow"), encoding: .utf8) else {
            return nil
        }
        return UUID(uuidString: data)
    }

    func remember(_ window: UUID) throws {
        try window.uuidString.write(to: root.appendingPathComponent("LastWindow"), atomically: true, encoding: .utf8)
    }

    func copies(of library: UUID) -> [OpenLibrary] {
        open.values.compactMap(\.value).filter { $0.store.id == library }
    }

    private func folder(for copy: UUID) -> URL {
        root.appendingPathComponent("Libraries", isDirectory: true)
            .appendingPathComponent(copy.uuidString, isDirectory: true)
    }

    private func register(
        _ library: Library, access: FolderAccess, token: UUID, name: String, sample: Bool, bookmark: Data?
    ) throws -> OpenLibrary {
        if let current = open[token]?.value {
            guard current.store.id == library.id else { throw WorkspaceError.changedLibrary }
            return current
        }
        // Losing a recent-libraries index must not overwrite a damaged index with a new empty one.
        if startupIssue != nil { throw LibraryError.corrupt }
        let location = LibraryLocation(
            id: token, libraryID: library.id, name: name, sample: sample, bookmark: bookmark
        )
        let updated = [location] + locations.filter { $0.id != token }
        try JSONEncoder().encode(updated).write(to: catalogURL, options: .atomic)
        locations = updated
        let result = OpenLibrary(location: location, store: library, folder: access)
        open[token] = WeakLibrary(result)
        return result
    }

    /// Restoration always uses a fresh private directory, never the current store.
    func create(name: String, sample: Bool = false, restoring archive: URL? = nil,
                password: String? = nil, composing archives: [URL] = []) async throws -> OpenLibrary {
        let token = UUID()
        let url = folder(for: token)
        let manager = FileManager.default
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var registered = false
        defer {
            if !registered { try? FileManager.default.removeItem(at: url) }
        }
        let access = FolderAccess(url)
        let destination = url.appendingPathComponent(Self.storeName)
        let source = archive.map(FolderAccess.init)
        let sources = archives.map(FolderAccess.init)
        guard sources.isEmpty || (!sample && archive == nil && password == nil) else { throw LibraryError.invalidCommand }
        let library = try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            if !sources.isEmpty {
                defer { withExtendedLifetime(sources) {} }
                return try await Library.compose(from: sources.map(\.url), to: destination)
            }
            if let source {
                defer { withExtendedLifetime(source) {} }
                if let password {
                    return try await Library.restoreBackup(from: source.url, password: password, to: destination)
                }
                return try await Library.restore(from: source.url, to: destination)
            }
            return try Library(at: destination)
        }.value
        if source != nil || !sources.isEmpty {
            // Use all known routes. A fork has a new ID, and two archived
            // snapshots can map the same source to different objects.
            let sourceIDs = try await library.recoverySourceIDs()
            var restrictions: [MemoryRestrictions] = []
            for place in locations where sourceIDs.contains(place.libraryID) {
                try Task.checkCancellation()
                let policy: MemoryRestrictions
                if let active = open[place.id]?.value {
                    policy = try await active.store.memoryRestrictions()
                } else if place.bookmark == nil {
                    let file = folder(for: place.id).appendingPathComponent(Self.storeName)
                    guard manager.fileExists(atPath: file.path) else { continue }
                    policy = try await Task.detached(priority: .userInitiated) {
                        try await Library(inspecting: file).memoryRestrictions()
                    }.value
                } else { continue } // Never open a closed external folder to discover policy.
                guard policy.library == place.libraryID else { throw WorkspaceError.changedLibrary }
                restrictions.append(policy)
            }
            try await library.carryForwardFromSources(restrictions)
            try Task.checkCancellation()
        }
        if sample { _ = try await SampleLibrary.populate(library) }
        let result = try register(library, access: access, token: token, name: name, sample: sample, bookmark: nil)
        registered = true
        return result
    }

    func reopen(_ token: UUID) async throws -> OpenLibrary {
        if let current = open[token]?.value { return current }
        guard let location = locations.first(where: { $0.id == token }) else { throw WorkspaceError.missingLibrary }
        let url: URL
        #if os(macOS)
        if let data = location.bookmark {
            var stale = false
            url = try URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI],
                          relativeTo: nil, bookmarkDataIsStale: &stale)
        } else {
            url = folder(for: token)
        }
        #else
        url = folder(for: token)
        #endif
        return try await attach(url, known: location)
    }

    func attach(_ url: URL, known: LibraryLocation? = nil) async throws -> OpenLibrary {
        let access = FolderAccess(url)
        let file = url.appendingPathComponent(Self.storeName)
        if let existing = open.values.compactMap(\.value).first(where: {
            $0.url.standardizedFileURL == url.standardizedFileURL
        }) {
            if let known, existing.location.libraryID != known.libraryID { throw WorkspaceError.changedLibrary }
            return existing
        }
        let library = try await Task.detached(priority: .userInitiated) {
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true, (values.fileSize ?? 0) > 0
            else { throw WorkspaceError.missingLibrary }
            return try Library(at: file)
        }.value
        if let known, known.libraryID != library.id { throw WorkspaceError.changedLibrary }
        let bookmark: Data?
        #if os(macOS)
        if known?.bookmark != nil || known == nil {
            bookmark = try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil,
                                            relativeTo: nil)
        } else {
            bookmark = nil
        }
        #else
        bookmark = nil
        #endif
        return try register(library, access: access, token: known?.id ?? UUID(),
                            name: known?.name ?? url.lastPathComponent, sample: known?.sample ?? false, bookmark: bookmark)
    }
}
