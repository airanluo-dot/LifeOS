import Foundation
import LifeCore
import LifeExtensions
import Testing

@Test func permissionsNeverSurviveAnUnapprovedTransition() async throws {
    let f = try ReadingFixture()
    defer { f.close() }
    let catalog = f.catalog, id = f.manifest.id
    let minimal = try f.revised { $0["capabilities"] = ["importDocument", "render"] }
    let richer = try f.revised { $0["version"] = 2 }
    let narrower = try f.revised { definition in
        definition["version"] = 3
        definition["capabilities"] = ["importDocument", "render"]
    }
    try await catalog.install(minimal, approving: [.importDocument, .render])
    let old = try await f.create()
    let oldPreview = try await catalog.prepareImport(f.document, module: id)
    await #expect(throws: ModuleError.denied) { try await catalog.install(richer) }
    await #expect(throws: ModuleError.denied) { try await catalog.exportOriginal(old, from: f.library) }
    await #expect(throws: ModuleError.versionConflict) {
        try await catalog.install(f.definition, approving: f.manifest.capabilities)
    }

    try await catalog.install(richer, approving: [.readSelection, .observeChanges, .exportOriginal])
    await #expect(throws: ModuleError.stalePreview) { try await catalog.commit(oldPreview, to: f.library) }
    let oldCard = await catalog.render(old)
    #expect(!oldCard.isFallback)
    try await catalog.install(narrower)
    await #expect(throws: ModuleError.denied) { try await catalog.rollback(id, to: 2) }
    let state = await catalog.installed()
    #expect(state.first?.manifest.version == 3)
    #expect(state.first?.releases.map(\.version) == [3, 2, 1])
    try await catalog.rollback(id, to: 2, approving: f.manifest.capabilities)

    let beforeDisable = try await catalog.prepareImport(f.document, module: id)
    try await catalog.disable(id)
    let fallback = await catalog.render(old)
    #expect(fallback.isFallback)
    await #expect(throws: ModuleError.unavailable) { try await catalog.prepareImport(f.document, module: id) }
    await #expect(throws: ModuleError.denied) { try await catalog.enable(id) }
    try await catalog.enable(id, approving: f.manifest.capabilities)
    await #expect(throws: ModuleError.stalePreview) { try await catalog.commit(beforeDisable, to: f.library) }
    let records = try await f.library.list()
    #expect(records == [old])

    let path = f.folder.appendingPathComponent("catalog.json")
    let reopened = try ExtensionCatalog(at: path)
    let installations = await reopened.installed()
    #expect(installations.first?.manifest.version == 2)
    #expect(installations.first?.enabled == true)
    try await reopened.uninstall(id)
    await #expect(throws: ModuleError.staleCatalog) { try await catalog.disable(id) }
    let removed = try ExtensionCatalog(at: path)
    let afterRemoval = await removed.installed()
    #expect(afterRemoval.isEmpty)
    await #expect(throws: ModuleError.denied) { try await removed.install(richer) }
    let bytes = try await f.library.original(old.ref)
    #expect(bytes == f.document)
    let audit = await removed.audit()
    #expect(audit.contains { $0.action == .rollback && !$0.allowed })
    #expect(audit.contains { $0.action == .uninstall && $0.allowed })
}

@Test func mismatchedSchemaRetainsOriginalAndAnchors() async throws {
    let f = try ReadingFixture()
    defer { f.close() }
    try await f.install()
    let original = try await f.create()
    let upgrade = try f.revised { $0["schema"] = 2; $0["version"] = 2 }
    try await f.catalog.install(upgrade)
    let current = try await f.create()
    let oldView = await f.catalog.render(original)
    let newView = await f.catalog.render(current)
    #expect(oldView.isFallback)
    #expect(!newView.isFallback)
    #expect(oldView.rows.map(\.ref) == original.content.fragments.map { original.ref($0.id) })
    #expect(current.schema == 2)
    let bytes = try await f.catalog.exportOriginal(original, from: f.library)
    #expect(bytes == f.document)

    try await f.catalog.rollback(f.manifest.id, to: 1)
    let restored = await f.catalog.render(original)
    #expect(!restored.isFallback)
    let unreadable = await f.catalog.render(current)
    #expect(unreadable.isFallback)
    #expect(unreadable.rows.map(\.value) == newView.rows.map(\.value))
}

@Test func damagedManifestStateFailsClosedWithoutTouchingLibrary() async throws {
    let f = try ReadingFixture()
    defer { f.close() }
    try await f.install()
    let record = try await f.create()
    let path = f.folder.appendingPathComponent("catalog.json")
    let state = try String(contentsOf: path, encoding: .utf8)
    let corrupt = state.replacingOccurrences(of: digest(f.definition), with: String(repeating: "f", count: 64))
    try Data(corrupt.utf8).write(to: path, options: .atomic)
    #expect(throws: ModuleError.damagedCatalog) { try ExtensionCatalog(at: path) }
    let view = await f.catalog.render(record)
    #expect(view.isFallback)
    let item = try await f.library.read(record.ref)
    #expect(item == record)
}

@Test func frozenImportRejectsAnotherCopyCancellationAndChangedFields() async throws {
    let f = try ReadingFixture()
    defer { f.close() }
    try await f.install()
    let preview = try await f.catalog.prepareImport(f.document, module: f.manifest.id, in: f.library)
    let folder = f.folder.appendingPathComponent("package")
    try await f.library.export(to: folder)
    let other = try await Library.restore(from: folder, to: f.folder.appendingPathComponent("copy.sqlite"))
    #expect(other.id == f.library.id)
    await #expect(throws: ModuleError.stalePreview) { try await f.catalog.commit(preview, to: other) }
    let cancelled = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await f.catalog.commit(preview, to: f.library)
    }
    await #expect(throws: CancellationError.self) { try await cancelled.value }

    let change = try f.revised { $0["titleKey"] = "renamed"; $0["version"] = 2 }
    await #expect(throws: ModuleError.versionConflict) { try await f.catalog.install(change) }
    let first = try await f.library.list(), second = try await other.list()
    #expect(first.isEmpty && second.isEmpty)
}
