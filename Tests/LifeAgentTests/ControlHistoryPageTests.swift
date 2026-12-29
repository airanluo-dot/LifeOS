import Foundation
import LifeCore
import Testing
@testable import LifeAgent

@Suite("Control Center · pinned checkpoints")
struct ControlHistoryPageTests {
    @Test func unseenEarlierCheckpointsDoNotMoveWhenASecondHostResumes() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let host = ControlScheduler(library: f.library)
        let first = WorkflowNode(name: "Extract", kind: .map)
        let gate = WorkflowNode(name: "Approve", kind: .approval, inputIndices: [])
        let graph = try await f.graph([first, gate], edges: [
            .init(from: first.id, to: gate.id, mapping: .output)
        ])
        let request = try await host.request(workflow: graph, inputs: f.inputs)
        let ticket = try await host.preview(request.ref)
        let paused = try await host.start(ticket, approval: ticket.fullLocalTestGrant)
        let page = try await host.store.historyPage(of: paused.ref, limit: 1)
        #expect(page.items.map(\.ref) == [paused.ref])
        #expect(page.items.first?.value.pendingApproval?.id == gate.id)
        let expected = try await host.store.history(of: paused.ref).map(\.ref)
        let second = ControlScheduler(library: try Library(at: f.directory.appendingPathComponent("library.sqlite")))
        let decision = try await second.preview(paused.ref)
        let done = try await second.start(decision, approval: decision.fullLocalTestGrant)
        #expect(done.value.state == .completed)
        var loaded = page.items.map(\.ref)
        var cursor = page.next
        while let pin = cursor {
            let prior = try await host.store.historyPage(of: pin, limit: 2)
            try #require(prior.items.first?.ref == pin && prior.items.count <= 2)
            loaded.append(contentsOf: prior.items.map(\.ref))
            try #require(loaded.count <= expected.count)
            cursor = prior.next
        }
        #expect(loaded == expected)
        #expect(loaded.last == request.ref && loaded.first == paused.ref)
        #expect(try await host.store.history(of: request.ref).first?.ref == done.ref)
        #expect(try await host.store.historyPage(of: request.ref).items.count == 1)
        #expect(try await host.store.historyPage(of: request.ref.latest).items.first?.ref == done.ref)
        await #expect(throws: ControlFailure.unavailable) { try await host.store.historyPage(of: graph) }
        let other = try await ReviewFixture.make()
        defer { other.close() }
        let foreign = ControlStore(library: other.library)
        await #expect(throws: LibraryError.wrongLibrary) { try await foreign.historyPage(of: paused.ref) }
    }
}
