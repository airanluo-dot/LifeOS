import AppKit
import LifeCore
import UniformTypeIdentifiers

/// All panels stay in the active document's presentation chain; only the URL crosses into a service.
@MainActor
enum FilePanels {
    private static func confirmed(_ panel: NSSavePanel) async -> Bool {
        if let parent = NSApp.keyWindow {
            return await panel.beginSheetModal(for: parent) == .OK
        }
        return await panel.begin() == .OK
    }

    static func files(_ title: String, multiple: Bool = false, types: [UTType] = [],
                      includeFolders: Bool = false) async -> [URL] {
        let panel = NSOpenPanel()
        panel.message = title
        panel.canChooseDirectories = includeFolders
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = multiple
        panel.resolvesAliases = false
        if !types.isEmpty { panel.allowedContentTypes = types }
        guard await confirmed(panel) else { return [] }
        return panel.urls
    }

    static func folder(_ message: String) async -> URL? {
        let panel = NSOpenPanel()
        panel.message = message
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.treatsFilePackagesAsDirectories = true
        guard await confirmed(panel) else { return nil }
        return panel.url
    }

    static func output(name: String, message: String) async -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        panel.message = message
        panel.canCreateDirectories = true
        guard await confirmed(panel) else { return nil }
        return panel.url
    }

    static func export(_ data: Data, name: String) async throws {
        guard let url = await output(name: name, message: tr("Choose where to save this file.")) else { return }
        try await Task.detached(priority: .userInitiated) {
            try FileAccess.scoped(url) { try data.write(to: url, options: .atomic) }
        }.value
    }

    static func archive(store: Library, objects: Set<UUID>? = nil, password: String? = nil) async throws -> URL? {
        guard let directory = await folder(tr("Choose where to create a new archive.")) else { return nil }
        let started = directory.startAccessingSecurityScopedResource()
        defer { if started { directory.stopAccessingSecurityScopedResource() } }
        let date = String(Date.now.ISO8601Format().prefix(10))
        let filename = "LifeOS-\(date)-\(UUID().uuidString.prefix(6))"
        if let password {
            let url = directory.appendingPathComponent(filename + ".lifeosbackup")
            try await store.backup(to: url, password: password)
            return url
        } else {
            let url = directory.appendingPathComponent(filename, isDirectory: true)
            try await store.export(to: url, objects: objects)
            return url
        }
    }
}

extension Workspace {
    func chooseImport() {
        guard hasFolderDestination else { notice = Notice(WorkspaceError.stale); return }
        chooseImport(under: focusedFolder?.ref)
    }

    func chooseImport(under parent: Reference?) {
        guard canSwitch else { return }
        let copy = session?.location.id
        Task {
            let urls = await FilePanels.files(
                tr("Select files or folders. Keep SRT or VTT captions beside their matching media."),
                multiple: true, includeFolders: true)
            guard canSwitch, !urls.isEmpty else { return }
            guard copy == session?.location.id else { notice = Notice(WorkspaceError.stale); return }
            stage(urls, under: parent)
        }
    }

    func chooseLibrary() {
        guard canSwitch else { return }
        Task {
            guard let folder = await FilePanels.folder(tr("Choose a library folder containing Library.sqlite.")) else {
                return
            }
            run(tr("Opening library…")) { workspace in
                let session = try await workspace.shelf.attach(folder)
                workspace.activate(session)
            }
        }
    }

    func chooseBackup() {
        guard canSwitch else { return }
        Task {
            if let url = await FilePanels.files(tr("Choose a LifeOS encrypted backup.")).first {
                prompt = Prompt(.restoreBackup(url))
            }
        }
    }

    func chooseArchive() {
        guard canSwitch else { return }
        Task {
            if let folder = await FilePanels.folder(tr("Choose the archive folder containing manifest.json.")) {
                prompt = Prompt(.restoreLibrary(folder))
            }
        }
    }

    func exportOriginal(_ record: Record) {
        guard let session else { return }
        run(tr("Reading original…")) { _ in
            let data = try await session.store.original(record.ref)
            try await FilePanels.export(data, name: record.originalName)
        }
    }

    func exportText(_ record: Record) {
        run(tr("Exporting text…")) { _ in
            try await FilePanels.export(Data(record.content.text.utf8), name: record.originalName + ".txt")
        }
    }

    func copy(_ ref: Reference) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(ref.url.absoluteString, forType: .string)
    }
}

/// A short-lived read-only copy for URL-based system viewers. The library original stays immutable.
final class ViewerFile: Sendable {
    private let folder: URL
    let url: URL

    static func supportsPreview(_ record: Record) -> Bool {
        let ext = (record.originalName as NSString).pathExtension.lowercased()
        return record.content.original != nil && [
            "pdf", "png", "jpg", "jpeg", "gif", "heic", "heif", "tiff", "webp", "txt", "csv",
            "m4a", "wav", "mp3", "aiff", "aac", "mov", "mp4", "m4v", "docx", "xlsx", "pptx"
        ].contains(ext)
    }

    private init(name: String, data: Data) throws {
        let manager = FileManager.default
        folder = manager.temporaryDirectory.appendingPathComponent("LifeOS-\(UUID())", isDirectory: true)
        url = folder.appendingPathComponent(name)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        do {
            try data.write(to: url, options: .withoutOverwriting)
            try manager.setAttributes([.posixPermissions: 0o400], ofItemAtPath: url.path)
        } catch {
            try? manager.removeItem(at: folder)
            throw error
        }
    }

    static func make(for record: Record, in library: Library) async throws -> ViewerFile {
        let bytes = try await library.original(record.ref)
        try Task.checkCancellation()
        return try ViewerFile(name: record.originalName, data: bytes)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }
}
