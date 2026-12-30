import Foundation
import LifeAgent
import LifeCore
import Testing
@testable import LifeWorkspace

@MainActor
@Suite("Tool and knowledge approvals in the native control center")
struct ControlResourcesTests {
    private struct Fixture {
        let root: URL
        let file: URL
        let library: Library
        let registry: ToolRegistry
        let resources: ControlResources

        @MainActor init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("Resources-\(UUID())")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            file = root.appendingPathComponent("Library.sqlite")
            library = try Library(at: file)
            registry = ToolRegistry(library: library)
            resources = ControlResources(library: library, registry: registry)
        }

        func close() { try? FileManager.default.removeItem(at: root) }
    }

    private func manifest(_ version: Int = 1) -> Data {
        Data("""
        {"format":"org.lifeos.tool","version":\(version),"api":1,"schema":1,
         "name":"Fixture","id":"fixture_headings","operation":"headings",
         "maxResults":\(version),"capabilities":["readSelection"]}
        """.utf8)
    }

    @Test func previewsAreBoundToReviewedCatalogAndPhysicalCopy() async throws {
        let f = try Fixture()
        defer { f.close() }
        let model = f.resources
        try await model.reload()
        let install = try await model.inspect(manifest: manifest())
        #expect(install.current == nil)
        #expect(install.required == [.readSelection])
        #expect(model.tools == ToolRegistry.builtins)
        #expect(try await f.registry.checkpoint() == nil)
        await #expect(throws: ToolboxError.permissionDenied) { try await model.apply(install, approved: []) }
        await #expect(throws: ToolboxError.permissionDenied) {
            try await model.apply(install, approved: [.readSelection, .locateSelection])
        }
        let copy = try Library(at: f.file)
        let otherRegistry = ToolRegistry(library: copy)
        let otherModel = ControlResources(library: copy, registry: otherRegistry)
        await #expect(throws: ToolboxError.changed) {
            try await otherModel.apply(install, approved: [.readSelection])
        }
        let mismatched = ControlResources(library: copy, registry: f.registry)
        await #expect(throws: LibraryError.wrongLibrary) { try await mismatched.reload() }
        try await otherRegistry.disable("lifeos_read")
        await #expect(throws: ToolboxError.changed) {
            try await model.apply(install, approved: [.readSelection])
        }
        try await model.refreshTools()
        let read = try #require(model.tools.first { $0.id == "lifeos_read" })
        #expect(!read.enabled)
        await #expect(throws: ToolboxError.permissionDenied) { try await model.inspect(read, removing: true) }
        let enable = try await model.inspect(read)
        #expect(enable.action == .enable)
        try await model.apply(enable, approved: [.readSelection])
        await #expect(throws: ToolboxError.changed) { try await model.inspect(read) }
        #expect(try await otherRegistry.catalog().count == ToolRegistry.builtins.count)
    }

    @Test func extensionLifecyclePersistsAndUninstallRevokesLiveSessions() async throws {
        let f = try Fixture()
        defer { f.close() }
        let model = f.resources
        let request = try await model.inspect(manifest: manifest())
        try await model.apply(request, approved: [.readSelection])
        try await model.reload()
        let one = try #require(model.tools.first { !$0.isBuiltin })
        #expect(one.enabled && one.version == 1)
        let disable = try await model.inspect(one)
        #expect(disable.required.isEmpty)
        try await model.apply(disable, approved: [])
        let enable = try await model.inspect(manifest: manifest())
        #expect(enable.action == .enable)
        try await model.apply(enable, approved: [.readSelection])
        let upgrade = try await model.inspect(manifest: manifest(2))
        #expect(upgrade.current?.version == 1)
        try await model.apply(upgrade, approved: [.readSelection])
        try await model.reload()
        let two = try #require(model.tools.first { !$0.isBuiltin })
        #expect(two.version == 2)
        let releases = try await model.releases(of: two)
        let rollback = try #require(releases.first)
        #expect(rollback.item.version == 1 && !rollback.item.enabled)
        #expect(try rollback.item.manifest() == manifest())
        try await model.apply(rollback, approved: [.readSelection])

        let reopened = try Library(at: f.file)
        let registry = ToolRegistry(library: reopened)
        let restarted = ControlResources(library: reopened, registry: registry)
        try await restarted.reload()
        let installed = try #require(restarted.tools.first { !$0.isBuiltin })
        #expect(installed.version == 1 && installed.enabled)
        #expect(installed.generation != one.generation)
        let records = try await reopened.commit([
            .create(kind: "note", content: Content(title: "Synthetic", text: "# Test\nReview\n"))
        ], reason: "test")
        let session = try await registry.open(inputs: records.map(\.ref), tools: [installed.id], expected: [installed])
        let output = try await session.invoke(name: installed.id, arguments: Data(#"{"index":1}"#.utf8))
        #expect(output.text.contains("# Test"))
        try await restarted.refreshTools()
        #expect(restarted.runtime.first { $0.id == installed.id }?.openSessions == 1)
        let remove = try await restarted.inspect(installed, removing: true)
        try await restarted.apply(remove, approved: [])
        #expect(await session.usage.closed)
        try await model.reload()
        #expect(model.tools == ToolRegistry.builtins)
        await #expect(throws: ToolboxError.permissionDenied) {
            try await f.registry.open(inputs: records.map(\.ref), tools: [installed.id])
        }
    }

    @Test func sourceReviewRestoresPinsAndRetainsMissingDocuments() async throws {
        let f = try Fixture()
        defer { f.close() }
        let model = f.resources
        let folder = f.root.appendingPathComponent("Checkout")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let file = folder.appendingPathComponent("Lesson.md")
        try Data("# Lesson\nDraft one".utf8).write(to: file)
        let pending = try await model.stage(directory: folder, name: "Lessons", space: .study)
        #expect(model.bindings.isEmpty)
        let imported = try await model.importSelected(pending.suggested, from: pending)
        try await model.reload()
        #expect(model.bindings == [imported.binding])
        let original = try #require(imported.records.first)
        try Data("# Lesson\nDraft two".utf8).write(to: file)
        let next = try await model.stage(directory: folder, name: "Lessons", space: .study, updating: imported.binding)
        let candidate = try #require(next.items.first)
        #expect(next.suggested.isEmpty && candidate.state == .changed)
        #expect(try await model.previous(candidate) == original)
        let update = try await model.importSelected([candidate.id], from: next)
        #expect(update.records.first?.id == original.id)
        #expect(update.records.first?.ref != original.ref)
        #expect(try await model.previous(candidate) == original)
        try FileManager.default.removeItem(at: file)
        let missing = try await model.stage(directory: folder, name: "Lessons", space: .study, updating: update.binding)
        #expect(missing.items.first?.state == .missing)
        await #expect(throws: KnowledgeError.stalePreview) { try await model.detach(imported.binding) }
        try await model.detach(update.binding)
        try await model.refreshBindings()
        #expect(model.bindings.isEmpty)
        #expect(try await f.library.latest(original.ref).content.text.contains("Draft two"))
    }

    @Test func outboundApprovalIsOneShotRevocableAndRequiresTheSameLibrary() async throws {
        let f = try Fixture()
        defer { f.close() }
        let source = try GitHubSource(owner: "fixture", repository: "lessons",
                                      ref: "codex/review", subdirectory: "Docs")
        let request = try f.resources.review(github: source, name: "Synthetic", space: .study)
        #expect(request.source == source && request.updating == nil)
        #expect(throws: KnowledgeError.stalePreview) { try request.check() }
        let other = try Library(at: f.file)
        #expect(throws: KnowledgeError.stalePreview) { try request.begin(in: other) }
        try request.begin(in: f.library)
        try request.check()
        #expect(throws: KnowledgeError.stalePreview) { try request.begin(in: f.library) }
        request.revoke()
        #expect(throws: KnowledgeError.stalePreview) { try request.check() }
        await #expect(throws: KnowledgeError.stalePreview) { try await f.resources.approveOnce(request) }
        #expect(try await f.library.list().isEmpty)
    }
}
