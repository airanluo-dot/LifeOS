import Foundation
import LifeCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

enum FileAccess {
    static let fileLimit = 256 * 1024 * 1024
    static let batchLimit = 384 * 1024 * 1024
    static let entryLimit = 256

    static func scoped<T>(_ url: URL, operation: () throws -> T) rethrows -> T {
        #if os(macOS)
        let didStart = url.startAccessingSecurityScopedResource()
        defer { if didStart { url.stopAccessingSecurityScopedResource() } }
        #endif
        return try operation()
    }

    /// Freeze source bytes before displaying the import confirmation.
    static func read(_ url: URL, limit: Int = fileLimit) throws -> Data {
        guard url.isFileURL, limit > 0 else { throw WorkspaceError.invalidFile }
        return try scoped(url) {
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard fd >= 0 else { throw WorkspaceError.invalidFile }
            defer { close(fd) }
            return try read(fd, limit: limit)
        }
    }

    fileprivate static func read(_ fd: Int32, limit: Int) throws -> Data {
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw WorkspaceError.invalidFile
        }
        guard info.st_size >= 0, info.st_size <= limit else { throw WorkspaceError.oversized }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        var bytes = Data()
        while let block = try handle.read(upToCount: min(limit - bytes.count + 1, 1_048_576)), !block.isEmpty {
            try Task.checkCancellation()
            bytes.append(block)
            guard bytes.count <= limit else { throw WorkspaceError.oversized }
        }
        var after = stat()
        guard bytes.count == info.st_size, fstat(fd, &after) == 0,
              FileStamp(info) == FileStamp(after) else { throw WorkspaceError.stale }
        return bytes
    }

    static func previewArchive(_ directory: URL) async throws -> ArchiveSummary {
        try await Task.detached(priority: .userInitiated) {
            try FileAccess.scoped(directory) { try Library.preview(from: directory) }
        }.value
    }
}

private struct FileStamp: Equatable {
    let seconds: Int64
    let nanoseconds: Int64
    let size: Int64
    let device: UInt64
    let inode: UInt64

    init(_ value: stat) {
        #if canImport(Darwin)
        let stamp = value.st_mtimespec
        #else
        let stamp = value.st_mtim
        #endif
        seconds = Int64(stamp.tv_sec)
        nanoseconds = Int64(stamp.tv_nsec)
        size = Int64(value.st_size)
        device = UInt64(truncatingIfNeeded: value.st_dev)
        inode = UInt64(value.st_ino)
    }

    var milliseconds: String? {
        let (whole, overflow) = seconds.multipliedReportingOverflow(by: 1000)
        let (value, carry) = whole.addingReportingOverflow(nanoseconds / 1_000_000)
        return overflow || carry ? nil : String(value)
    }
}

private enum ImportIssue: LocalizedError {
    case unreadable(String), limit

    var errorDescription: String? {
        switch self {
        case let .unreadable(path):
            fmt("Cannot import %@. Choose readable files or folders without links, aliases, packages or overlapping selections.", path)
        case .limit:
            tr("Choose a smaller folder. Each import can contain 256 files and folders, up to 256 MiB per file and 384 MiB in total.")
        }
    }
}

/// Only transient import metadata contains URLs. No host path is serialized into the library.
private struct ImportWalk {
    struct Source: Sendable {
        let id = UUID()
        let url: URL
        let path: String
        let parent: UUID?
        let data: Data?
        let modified: String?

        var pair: URL { url.deletingPathExtension().standardizedFileURL }
    }

    var items: [Source] = []
    var skippedHidden = 0
    private var remaining = FileAccess.batchLimit
    private var visited = Set<URL>()
    private var checking = ""

    mutating func scan(_ urls: [URL]) throws {
        guard !urls.isEmpty, urls.count <= FileAccess.entryLimit else { throw ImportIssue.limit }
        for url in urls {
            guard url.isFileURL else { throw WorkspaceError.invalidFile }
            do {
                try FileAccess.scoped(url) {
                    try visit(url, name: url.path, parentFD: AT_FDCWD, parent: nil, path: url.lastPathComponent)
                }
            } catch is CancellationError { throw CancellationError() }
            catch WorkspaceError.stale { throw WorkspaceError.stale }
            catch WorkspaceError.oversized { throw ImportIssue.limit }
            catch { throw ImportIssue.unreadable(checking) }
        }
    }

    private mutating func visit(_ url: URL, name: String, parentFD: Int32, parent: UUID?, path: String) throws {
        try Task.checkCancellation()
        checking = path
        let label = url.lastPathComponent
        guard label != ".", label != "..", label != "/", !label.contains("\\"),
              !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !label.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw WorkspaceError.invalidFile }
        guard items.count < FileAccess.entryLimit else { throw WorkspaceError.oversized }
        guard visited.insert(url.standardizedFileURL).inserted, !name.contains("\0") else {
            throw WorkspaceError.invalidFile
        }
        var info = stat()
        guard fstatat(parentFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw WorkspaceError.invalidFile }
        let isFolder = (info.st_mode & S_IFMT) == S_IFDIR
        guard isFolder || (info.st_mode & S_IFMT) == S_IFREG else { throw WorkspaceError.invalidFile }
        #if os(macOS)
        let attributes = try url.resourceValues(forKeys: [.isAliasFileKey, .isPackageKey, .isHiddenKey])
        if parent != nil && attributes.isHidden == true { skippedHidden += 1; return }
        guard attributes.isAliasFile != true, !isFolder || attributes.isPackage != true else {
            throw WorkspaceError.invalidFile
        }
        #endif
        // Child lookup is relative to an already-open directory. Never follow a symlink,
        // including one substituted between enumeration and opening the candidate.
        let fd = openat(parentFD, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | (isFolder ? O_DIRECTORY : 0))
        guard fd >= 0 else { throw WorkspaceError.invalidFile }
        defer { close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0, FileStamp(info) == FileStamp(opened) else { throw WorkspaceError.stale }
        let bytes = isFolder ? nil : try FileAccess.read(fd, limit: min(remaining, FileAccess.fileLimit))
        let source = Source(url: url, path: path, parent: parent, data: bytes, modified: FileStamp(opened).milliseconds)
        items.append(source)
        if let bytes { remaining -= bytes.count }
        if isFolder {
            for child in try names(in: fd) {
                try visit(url.appendingPathComponent(child), name: child, parentFD: fd, parent: source.id,
                          path: path + "/" + child)
            }
        }
        var after = stat()
        guard fstatat(parentFD, name, &after, AT_SYMLINK_NOFOLLOW) == 0,
              FileStamp(opened) == FileStamp(after) else { throw WorkspaceError.stale }
    }

    private mutating func names(in fd: Int32) throws -> [String] {
        let copy = dup(fd)
        guard copy >= 0 else { throw WorkspaceError.invalidFile }
        guard let directory = fdopendir(copy) else { close(copy); throw WorkspaceError.invalidFile }
        defer { closedir(directory) }
        var result = [String]()
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let entry = readdir(directory) else {
                guard errno == 0 else { throw WorkspaceError.invalidFile }
                break
            }
            let candidate = withUnsafeBytes(of: &entry.pointee.d_name) { bytes in
                String(validating: bytes.prefix { $0 != 0 }, as: UTF8.self)
            }
            guard let name = candidate, !name.isEmpty, !name.contains("/") else { throw WorkspaceError.invalidFile }
            if name == "." || name == ".." { continue }
            if name.hasPrefix(".") {
                skippedHidden += 1
                guard skippedHidden <= 16_384 else { throw WorkspaceError.oversized }
                continue
            }
            guard result.count < FileAccess.entryLimit else { throw WorkspaceError.oversized }
            result.append(name)
        }
        return result.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}

struct ImportBatch: Sendable, Identifiable {
    struct Entry: Identifiable, Sendable {
        let id: UUID
        let revision = UUID()
        let parent: UUID?
        let path: String
        let kind: String
        let content: Content
        let data: Data?
        let duplicate: Bool
        let subtitle: String?
        let companion: UUID?
        var isFolder: Bool { kind == "folder" }
    }

    let id = UUID()
    let copy: UUID?
    let target: Record?
    let items: [Entry]
    let skippedHidden: Int
    var totalBytes: Int { items.reduce(0) { $0 + ($1.data?.count ?? 0) } }
    var hasFolders: Bool { items.contains(where: \.isFolder) }
    var initialSelection: Set<UUID> { Set(items.filter { !$0.duplicate || $0.parent != nil }.map(\.id)) }

    /// A selected child always retains its ancestry. A cleared directory excludes every descendant.
    func toggling(_ entry: Entry, on: Bool, selection: Set<UUID>) -> Set<UUID> {
        var next = selection
        var subtree: Set<UUID> = [entry.id]
        for member in items where member.parent.map(subtree.contains) == true { subtree.insert(member.id) }
        if !on { return next.subtracting(subtree) }
        next.formUnion(subtree)
        var ancestor = entry.parent
        for member in items.reversed() where member.id == ancestor {
            next.insert(member.id)
            ancestor = member.parent
        }
        return next
    }

    static func stage(urls: [URL], in library: Library?, copy: UUID?, under parent: Reference? = nil) async throws -> ImportBatch {
        let target: Record?
        if let parent {
            guard let library, parent.fragment == nil, parent.revision != nil else { throw LibraryError.invalidReference }
            let item = try await library.latest(parent)
            guard item.ref == parent, item.kind == "folder", item.content.fields["deleted"] != "true"
            else { throw LibraryError.conflict }
            target = item
        } else { target = nil }
        let worker = Task.detached(priority: .userInitiated) {
            var walk = ImportWalk()
            try walk.scan(urls)
            return walk
        }
        let walk = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: { worker.cancel() }
        let captions = Dictionary(grouping: walk.items.filter {
            $0.data != nil && ["vtt", "srt"].contains($0.url.pathExtension.lowercased())
        }, by: \.pair)
        var result = [Entry](), seen = Set<String>()
        for source in walk.items {
            try Task.checkCancellation()
            var content = Content(title: source.url.lastPathComponent)
            var kind = "folder", subtitle: String?, companion: UUID?
            var duplicate = false
            if let bytes = source.data {
                var item = try ImportItem(name: source.url.lastPathComponent, data: bytes)
                if ["audio", "video"].contains(item.kind), let matches = captions[source.pair], matches.count == 1,
                   let caption = matches.first, let data = caption.data, data.count <= 4 * 1024 * 1024,
                   let transcript = String(validating: data, as: UTF8.self),
                   let combined = try? ImportItem(name: source.url.lastPathComponent, data: bytes, transcript: transcript) {
                    item = combined
                    subtitle = caption.url.lastPathComponent
                    companion = caption.id
                }
                guard let hash = item.content.original else { throw LibraryError.malformed }
                let existing = try await library?.duplicates(of: hash) ?? []
                duplicate = !seen.insert(hash).inserted || !existing.isEmpty
                content = item.content
                kind = item.kind
            }
            content.fields["file.modifiedMS"] = source.modified
            result.append(Entry(id: source.id, parent: source.parent, path: source.path, kind: kind, content: content,
                                data: source.data, duplicate: duplicate, subtitle: subtitle, companion: companion))
        }
        return ImportBatch(copy: copy, target: target, items: result, skippedHidden: walk.skippedHidden)
    }

    func commit(selected: Set<UUID>, space: Space, to store: Library) async throws -> [Record] {
        let approved = items.filter { selected.contains($0.id) }
        guard !approved.isEmpty, approved.count == selected.count else { throw WorkspaceError.empty }
        let byParent = Dictionary(grouping: approved, by: \.parent)
        let libraryID = store.id
        func children(_ parent: UUID?) -> [Reference] {
            (byParent[parent] ?? []).map { Reference(library: libraryID, object: $0.id, revision: $0.revision) }
        }
        func insertion(_ entry: Entry) throws -> Change {
            if let parent = entry.parent, !selected.contains(parent) { throw LibraryError.invalidCommand }
            var body = entry.content
            if entry.isFolder { body.links = children(entry.id) }
            if let caption = entry.companion, !selected.contains(caption), let bytes = entry.data {
                let raw = try ImportItem(name: body.title, data: bytes)
                body = raw.content
                body.fields["file.modifiedMS"] = entry.content.fields["file.modifiedMS"]
            }
            return .insert(id: entry.id, revision: entry.revision, kind: entry.kind, space: space, content: body)
        }
        var changes = try approved.filter { !$0.isFolder }.map(insertion)
        changes += try approved.reversed().filter(\.isFolder).map(insertion)
        if let target {
            var body = target.content
            body.links += children(nil)
            changes.append(.revise(base: target.ref, content: body))
        }
        let records = try await store.commit(changes, originals: approved.compactMap(\.data),
                                             reason: "import.files", request: id)
        let indexed = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
        return try approved.map { candidate in
            guard let record = indexed[candidate.id] else { throw LibraryError.corrupt }
            return record
        }
    }
}

extension Workspace {
    func stage(_ urls: [URL], under parent: Reference? = nil) {
        guard canSwitch else { return }
        run(tr("Checking files…")) { workspace in
            let batch = try await ImportBatch.stage(urls: urls, in: workspace.session?.store,
                                                    copy: workspace.session?.location.id, under: parent)
            workspace.prompt = Prompt(.importFiles(batch))
        }
    }

    func importBatch(_ batch: ImportBatch, selected: Set<UUID>, into space: Space) async throws {
        guard batch.copy == session?.location.id else { throw WorkspaceError.stale }
        let destination: OpenLibrary
        if let session { destination = session }
        else { destination = try await shelf.create(name: tr("My Library")) }
        let records = try await batch.commit(selected: selected, space: space, to: destination.store)
        if session == nil { activate(destination) }
        destination.changed()
        if let first = records.first {
            let mode = context.browsing
            try await visit(first.ref, reason: tr("Import"), as: mode.isSpatial ? mode : .library)
            if mode.isSpatial { atlasCommand = AtlasCommand(.locate(first.ref)) }
        }
    }
}
