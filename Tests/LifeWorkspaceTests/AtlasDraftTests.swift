import Foundation
import LifeCore
import Testing
@testable import LifeWorkspace

@MainActor
@Suite("Creating records directly in the two diagrams")
struct AtlasDraftTests {
    private func draft(_ workspace: Workspace) throws -> AtlasDraft {
        let prompt = try #require(workspace.prompt)
        guard case .atlasDraft(let value) = prompt.content else { throw WorkspaceError.stale }
        workspace.prompt = nil
        return value
    }

    @Test func createInFocusedFolderIsAtomicRetriableAndNeverWritesToAnotherCopy() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let shelf = LibraryShelf(root: dir)
        let session = try await shelf.create(name: "Draft")
        let parent = try await session.store.createFolder(title: "Notes", space: .restricted)
        let workspace = Workspace(shelf: shelf)
        workspace.activate(session)
        workspace.changeDestination(.worldTree)
        var state = AtlasState()
        state.scope = parent.id
        workspace.context.atlas = state
        let model = AtlasModel()
        model.size = CGSize(width: 800, height: 580)
        await model.load(workspace, session: session)
        #expect(workspace.focusedFolder?.ref == parent.ref)
        workspace.requestRecord("note")
        let submission = try draft(workspace)
        #expect(submission.parent?.space == .restricted)
        model.handle(.newNote(parent.ref), workspace: workspace)
        let stale = try draft(workspace)
        let body = Content(title: "A note", text: "Created within a folder")
        try await workspace.commitDraft(submission, body: body, space: .restricted)
        try await workspace.commitDraft(submission, body: body, space: .restricted)
        await model.load(workspace, session: session)
        let rows = try await session.store.atlasItems()
        #expect(rows.count == 2)
        #expect(rows.last?.id == submission.object)
        #expect(rows.last?.parent == parent.id)
        #expect(rows.last?.space == .restricted)
        #expect(workspace.focus == rows.last?.ref)
        #expect(workspace.context.browsing == .worldTree)
        #expect(model.layout?.node(submission.object)?.parent == 0)
        #expect(try await session.store.read(parent.ref).content.links.isEmpty)
        await #expect(throws: LibraryError.conflict) {
            try await workspace.commitDraft(stale, body: body, space: .restricted)
        }
        #expect(try await session.store.atlasItems() == rows)
        let other = try await shelf.create(name: "Different")
        workspace.activate(other)
        await #expect(throws: WorkspaceError.changedLibrary) {
            try await workspace.commitDraft(submission, body: body, space: .restricted)
        }
        #expect(try await other.store.atlasItems().isEmpty)
    }

    @Test func newEventUsesThePointedInstantEvenWhenTimeRunsUpward() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let shelf = LibraryShelf(root: dir)
        let session = try await shelf.create(name: "Time")
        let stamp: Int64 = 1_782_864_123_456
        let existing = try await session.store.commit([
            .create(kind: "event", content: Content(title: "Before", occurredMS: stamp - 100_000)),
            .create(kind: "event", content: Content(title: "After", occurredMS: stamp + 100_000))
        ], reason: "Synthetic dates")
        let workspace = Workspace(shelf: shelf)
        workspace.activate(session)
        workspace.changeDestination(.superTimeline)
        let model = AtlasModel()
        model.size = CGSize(width: 860, height: 500)
        await model.load(workspace, session: session)
        model.handle(.reverse, workspace: workspace)
        let frame = try #require(model.timeFrame())
        let pointed = frame.time(atY: frame.y(for: stamp))
        model.handle(.newEvent(pointed), workspace: workspace)
        let value = try draft(workspace)
        #expect(value.sourceMS == stamp)
        var body = Content(title: "Pointed event")
        try value.applyTime(to: &body, date: stamp.instant, exact: true)
        #expect(body.occurredMS == stamp && body.precision == "millisecond")
        try await workspace.commitDraft(value, body: body, space: .study)
        await model.load(workspace, session: session)
        let inserted = try #require(workspace.focus)
        #expect(workspace.context.browsing == .superTimeline)
        #expect(try await session.store.read(inserted).content.occurredMS == stamp)
        #expect(model.state.timeline.reversed)
        #expect(model.timeFrame()?.nodes.map(\.item.ref) == [existing[1].ref, inserted, existing[0].ref])
        try value.applyTime(to: &body, date: Date(timeIntervalSince1970: 480.12), exact: false)
        #expect(body.occurredMS == 480_000 && body.precision == "minute")
        try value.applyTime(to: &body, date: nil, exact: true)
        #expect(body.occurredMS == nil)
        model.state.recorded = true
        model.handle(.newEvent(stamp), workspace: workspace)
        #expect(workspace.prompt == nil)
        workspace.requestRecord("event")
        #expect(try draft(workspace).sourceMS == nil)
    }

    @Test func firstRecordInAnEmptyDiagramReplacesTheEmptyState() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let shelf = LibraryShelf(root: dir)
        for mode in [Destination.worldTree, .superTimeline] {
            let session = try await shelf.create(name: mode.rawValue)
            let workspace = Workspace(shelf: shelf)
            workspace.activate(session)
            workspace.changeDestination(mode)
            let model = AtlasModel()
            model.size = CGSize(width: 725, height: 465)
            await model.load(workspace, session: session)
            #expect(!model.hasContent(mode))
            #expect(!model.canZoom(mode, inward: true))
            workspace.requestRecord(mode == .worldTree ? "note" : "event")
            let value = try draft(workspace)
            #expect(value.parent == nil)
            try await workspace.commitDraft(value, body: Content(title: "First"), space: .personal)
            await model.load(workspace, session: session)
            #expect(model.hasContent(mode))
            #expect(model.canZoom(mode, inward: true))
            #expect(model.visibleSelection(mode)?.id == value.object)
            model.handle(.toggleList, workspace: workspace)
            #expect(model.isList(mode))
            model.handle(.fit, workspace: workspace)
            #expect(!model.isList(mode))
            #expect(model.zoomLabel(mode) == "100%")
        }
    }

    @Test func aShortcutIssuedWhileFocusingTargetsTheRequestedBranch() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let shelf = LibraryShelf(root: dir)
        let session = try await shelf.create(name: "Fast changes")
        let folder = try await session.store.createFolder(title: "Selected")
        let workspace = Workspace(shelf: shelf)
        workspace.activate(session)
        workspace.changeDestination(.worldTree)
        #expect(!workspace.hasFolderDestination)
        let model = AtlasModel()
        await model.load(workspace, session: session)
        #expect(workspace.hasFolderDestination)
        model.handle(.focus(folder.id), workspace: workspace)
        workspace.requestRecord("note")
        #expect(try draft(workspace).parent?.ref == folder.ref)
        model.handle(.root, workspace: workspace)
        workspace.requestRecord("note")
        #expect(try draft(workspace).parent == nil)
    }

    @Test func consecutiveNotesUseTheirReceiptsBeforeTheNextLayout() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let shelf = LibraryShelf(root: dir)
        let session = try await shelf.create(name: "Capture")
        let folder = try await session.store.createFolder(title: "Inbox")
        let workspace = Workspace(shelf: shelf)
        workspace.activate(session)
        workspace.changeDestination(.worldTree)
        var state = AtlasState()
        state.scope = folder.id
        workspace.context.atlas = state
        let model = AtlasModel()
        await model.load(workspace, session: session)
        var heads = Set<Reference>()
        for i in 0..<12 {
            workspace.requestRecord("note")
            let fresh = try draft(workspace)
            let destination = try #require(fresh.parent)
            #expect(destination.id == folder.id)
            #expect(heads.insert(destination.ref).inserted)
            #expect(try await session.store.latest(folder.ref).ref == destination.ref)
            try await workspace.commitDraft(fresh, body: Content(title: "Note \(i)"), space: .personal)
        }
        let last = try #require(workspace.focus)
        #expect(try await session.store.latest(folder.ref).content.links.count == 12)
        await model.load(workspace, session: session)
        #expect(model.layout?.nodes.count == 13)
        #expect(model.visibleSelection(.worldTree)?.ref == last)
        session.changed()
        #expect(!workspace.hasFolderDestination)
        workspace.requestRecord("note")
        #expect(workspace.prompt == nil)
        #expect(workspace.notice != nil)
    }
}
