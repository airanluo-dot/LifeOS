import Foundation
import LifeAgent
import LifeCore
import Testing
@testable import LifeWorkspace

@MainActor
@Suite("Suspending a shared control center")
struct ControlResourceSuspensionTests {
    @Test func paneCancellationIsLocalAndSuspensionInvalidatesEveryOutstandingReview() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Knowledge-\(UUID())")
        let checkout = root.appendingPathComponent("Checkout")
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("# Synthetic lesson".utf8).write(to: checkout.appendingPathComponent("Lesson.md"))
        let library = try Library(at: root.appendingPathComponent("Library.sqlite"))
        let model = ControlResources(library: library, registry: ToolRegistry(library: library))
        let original = model.knowledgeEpoch
        let source = try GitHubSource(owner: "fixture", repository: "test", ref: "demo")

        let first = try await model.stage(directory: checkout, name: "First", space: .study)
        let second = try await model.stage(directory: checkout, name: "Second", space: .study)
        let closedPane = try model.review(github: source, name: "First", space: .study)
        let active = try model.review(github: source, name: "Second", space: .study)
        let waiting = try model.review(github: source, name: "Third", space: .study)
        // Closing one pane must leave another window's request usable.
        first.revoke()
        closedPane.revoke()
        #expect(model.knowledgeEpoch == original)
        try active.begin(in: library)
        try active.check()
        await #expect(throws: ReviewError.revoked) {
            try await model.importSelected(first.suggested, from: first)
        }
        let committed = try await model.importSelected(second.suggested, from: second)

        let staged = try await model.stage(directory: checkout, name: "Third", space: .study)
        let chosen = Set(staged.items.map(\.id))
        let before = try await library.changeSequence()
        model.suspend()
        #expect(model.knowledgeEpoch != original)
        #expect(throws: KnowledgeError.stalePreview) { try active.check() }
        #expect(throws: KnowledgeError.stalePreview) { try waiting.begin(in: library) }
        await #expect(throws: ReviewError.revoked) { try await model.importSelected(chosen, from: staged) }
        #expect(try await library.changeSequence() == before)
        try await model.reload()
        #expect(model.bindings == [committed.binding])

        // Waking does not restore authority. A new review can start immediately.
        let fresh = try model.review(github: source, name: "Fresh", space: .study)
        try fresh.begin(in: library)
        try fresh.check()
        fresh.revoke()
        let reconsidered = try await model.stage(directory: checkout, name: "Third", space: .study)
        let accepted = try await model.importSelected(Set(reconsidered.items.map(\.id)), from: reconsidered)
        #expect(accepted.records.count == 1)
    }
}
