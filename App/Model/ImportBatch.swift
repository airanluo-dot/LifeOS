import Foundation
import LifeCore

enum FileAccess {
    static let fileLimit = 256 * 1024 * 1024
    static let batchLimit = 384 * 1024 * 1024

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
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                throw WorkspaceError.invalidFile
            }
            guard let size = values.fileSize, size <= limit else { throw WorkspaceError.oversized }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var bytes = Data()
            while let block = try handle.read(upToCount: min(limit - bytes.count + 1, 1_048_576)), !block.isEmpty {
                try Task.checkCancellation()
                bytes.append(block)
                guard bytes.count <= limit else { throw WorkspaceError.oversized }
            }
            guard bytes.count == size else { throw WorkspaceError.stale }
            return bytes
        }
    }

    static func previewArchive(_ directory: URL) async throws -> ArchiveSummary {
        try await Task.detached(priority: .userInitiated) {
            try scoped(directory) { try Library.preview(from: directory) }
        }.value
    }
}

struct ImportBatch: Sendable, Identifiable {
    struct Entry: Identifiable, Sendable {
        let item: ImportItem
        let duplicate: Bool
        let subtitle: String?
        var id: UUID { item.id }
    }

    let id = UUID()
    let copy: UUID?
    let items: [Entry]
    var totalBytes: Int { items.reduce(0) { $0 + $1.item.data.count } }

    static func stage(urls: [URL], in library: Library?, copy: UUID?) async throws -> ImportBatch {
        guard !urls.isEmpty, urls.count <= 256 else { throw WorkspaceError.oversized }
        func base(_ url: URL) -> URL { url.deletingPathExtension().standardizedFileURL }
        let subtitles = Dictionary(grouping: urls.filter {
            ["vtt", "srt"].contains($0.pathExtension.lowercased())
        }, by: base)
        var originals: [URL: Data] = [:]
        var remaining = FileAccess.batchLimit
        for url in urls where originals[url] == nil {
            try Task.checkCancellation()
            let bytes = try FileAccess.read(url, limit: min(remaining, FileAccess.fileLimit))
            originals[url] = bytes
            remaining -= bytes.count
        }
        var result: [Entry] = []
        var seen = Set<String>()
        for url in urls {
            try Task.checkCancellation()
            guard let bytes = originals[url] else { throw WorkspaceError.invalidFile }
            var item = try ImportItem(name: url.lastPathComponent, data: bytes)
            var subtitleName: String?
            if ["audio", "video"].contains(item.kind),
               let candidates = subtitles[base(url)], candidates.count == 1,
               let companion = candidates.first, let raw = originals[companion],
               let transcript = String(data: raw, encoding: .utf8) {
                // If cue parsing fails, the preview explicitly offers original-only preservation.
                if let combined = try? ImportItem(name: url.lastPathComponent, data: bytes, transcript: transcript) {
                    item = combined
                    subtitleName = companion.lastPathComponent
                }
            }
            guard let hash = item.content.original else { throw LibraryError.malformed }
            let existing = try await library?.duplicates(of: hash) ?? []
            let first = seen.insert(hash).inserted
            result.append(Entry(item: item, duplicate: !first || !existing.isEmpty, subtitle: subtitleName))
        }
        return ImportBatch(copy: copy, items: result)
    }

    func commit(selected: Set<UUID>, space: Space, to store: Library) async throws -> [Record] {
        let approved = items.filter { selected.contains($0.id) }
        guard !approved.isEmpty else { throw WorkspaceError.empty }
        return try await store.commit(approved.map {
            .create(id: $0.id, kind: $0.item.kind, space: space, content: $0.item.content)
        }, originals: approved.map(\.item.data), reason: "import.files", request: id)
    }
}

extension Workspace {
    func stage(_ urls: [URL]) {
        guard canSwitch else { return }
        run(tr("Checking files…")) { workspace in
            let batch = try await ImportBatch.stage(urls: urls, in: workspace.session?.store,
                                                    copy: workspace.session?.location.id)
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
            try await visit(first.ref, reason: tr("Import"), as: .library)
        }
    }
}
