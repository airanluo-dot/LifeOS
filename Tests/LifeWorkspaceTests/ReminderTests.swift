import Foundation
import LifeCore
import LifeAgent
import Testing
@testable import LifeWorkspace

@MainActor
@Test func aReminderOnlyRequestsPermissionAndCanBeRevoked() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let shelf = LibraryShelf(root: root)
    let session = try await shelf.create(name: "Reminder", sample: true)
    let item = try #require(try await session.store.list(kind: "claim").first)
    let definition = try await session.reminder.create([item.ref],
        trigger: .interval(nextMS: 1000, periodMS: 3600000, missed: .coalesce), in: session)
    #expect(definition.kind == "taskDefinition")
    await session.reminder.tick(in: session, atMS: 999)
    #expect(session.reminder.pending == nil)
    await session.reminder.tick(in: session, atMS: 1000)
    let request = try #require(session.reminder.pending)
    #expect(request.inputs == [item.ref])
    #expect(try await session.store.list(kind: "artifact").isEmpty)
    let window = Workspace(shelf: shelf)
    window.activate(session)
    try await window.review.prepare([item.ref], in: session, using: .sources, request: request)
    #expect(window.review.excerpts.map(\.text) == [item.content.text])
    let output = try await window.review.approve(read: true, draft: true)
    #expect(output.artifact.content.links == [item.ref])
    #expect(session.reminder.pending == nil)
    #expect(session.reminder.active != nil)
    await session.reminder.tick(in: session, atMS: 3601000)
    let later = try #require(session.reminder.pending)
    #expect(later.id != request.id)
    try await window.review.prepare([item.ref], in: session, using: .sources, request: later)
    try await window.review.revoke()
    #expect(session.reminder.pending == nil)
    #expect(session.reminder.active == nil)
    #expect(try await session.store.list(kind: "artifact").count == 1)
    #expect(try await session.store.list(kind: "run").count == 2)
    #expect(session.liveRuns.isEmpty)
}

@MainActor
@Test func aMigratedLinkAlwaysGetsAnOwnerChoice() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let shelf = LibraryShelf(root: root)
    let original = try await shelf.create(name: "Original", sample: true)
    let audio = try #require(try await original.store.list(kind: "audio").first)
    let target = audio.ref(audio.content.fragments[1].id)
    let archive = root.appendingPathComponent("Archive")
    try await original.store.export(to: archive)
    let new = try await shelf.create(name: "Fork", composing: [archive])
    let workspace = Workspace(shelf: shelf)
    workspace.activate(new)
    try await workspace.proposeMigration(target)
    #expect(workspace.focus == nil)
    guard case .migrated(let choices) = workspace.prompt?.content else {
        Issue.record("Expected explicit choice")
        return
    }
    #expect(choices.count == 1)
    #expect(choices.first?.library == new.store.id)
    #expect(choices.first?.fragment == target.fragment)
}
