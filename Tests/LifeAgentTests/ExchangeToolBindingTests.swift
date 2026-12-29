import Foundation
import LifeCore
import Testing
@testable import LifeAgent

@Suite("Control exchange · frozen tool manifests")
struct ExchangeToolBindingTests {
    private let original = Data(#"""
    {"format":"org.lifeos.tool","version":1,"api":1,"schema":1,
     "name":"Synthetic lines","id":"fixture_lines","operation":"matchingLines",
     "maxResults":2,"caseSensitive":false,"capabilities":["readSelection"]}
    """#.utf8)
    private let upgrade = Data(#"""
    {"format":"org.lifeos.tool","version":2,"api":1,"schema":1,
     "name":"Synthetic count","id":"fixture_lines","operation":"countOccurrences",
     "caseSensitive":false,"capabilities":["readSelection"]}
    """#.utf8)

    private func call(_ worker: AgentDefinition) -> WorkflowNode {
        WorkflowNode(name: "Match", kind: .tool, agentID: worker.id, inputIndices: [1],
                     tool: "fixture_lines", arguments: #"{"index":1,"query":"试"}"#)
    }

    private func checkpoint(_ fixture: ReviewFixture, _ engine: ControlScheduler,
                            _ worker: AgentDefinition, _ nodes: [WorkflowNode]) async throws -> SavedRun {
        try await engine.registry.install(original, approving: [.readSelection])
        let edges = zip(nodes, nodes.dropFirst()).map { WorkflowEdge(from: $0.0.id, to: $0.1.id) }
        let workflow = try await fixture.graph(nodes, edges: edges, agents: [worker])
        let requested = try await engine.request(workflow: workflow, inputs: fixture.inputs)
        let ticket = try await engine.preview(requested.ref)
        let waiting = try await engine.start(ticket, approval: ticket.fullLocalTestGrant)
        #expect(waiting.value.state == .awaitingApproval)
        #expect(waiting.value.toolBindings.count == 1)
        return waiting
    }

    @Test func toolFreeRunDoesNotDependOnCatalogHealth() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let engine = ControlScheduler(library: f.library)
        // Occupy the catalog identity with a synthetic non-catalog record.
        _ = try await f.library.commit([
            .create(id: engine.registry.catalogRef.object, kind: "note", content: Content(title: "Synthetic"))
        ], reason: "synthetic")
        await #expect(throws: ToolboxError.damagedCatalog) { try await engine.registry.snapshotCatalog() }
        let worker = AgentDefinition(name: "Reader", role: "Read", task: "Compare", tools: ["fixture_lines"])
        let graph = try await f.graph([WorkflowNode(name: "Compare", agentID: worker.id)], agents: [worker])
        let run = try await engine.request(workflow: graph, inputs: f.inputs)
        let ticket = try await engine.preview(run.ref)
        #expect(ticket.catalogRevision == nil && ticket.tools.isEmpty && ticket.offeredTools.isEmpty)
        let done = try await engine.start(ticket, approval: ticket.fullLocalTestGrant)
        #expect(done.value.state == .completed && done.value.toolBindings.isEmpty)
        let exported = try await engine.store.bundle(for: done.ref, includeOutputs: true)
        #expect(exported.tools.isEmpty && exported.artifacts.count == 1)
    }

    @Test func completedToolSurvivesUpgradeAndRemovalAcrossRestart() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let first = ControlScheduler(library: f.library)
        let worker = AgentDefinition(name: "Reader", role: "Read", task: "Locate", tools: ["fixture_lines"])
        let gate = WorkflowNode(name: "Check", kind: .approval)
        let waiting = try await checkpoint(f, first, worker, [call(worker), gate])
        let before = try await first.store.bundle(for: waiting.ref, includeOutputs: true)
        await first.shutdown()

        let db = try Library(at: f.directory.appendingPathComponent("library.sqlite"))
        let next = ControlScheduler(library: db)
        try await next.registry.install(upgrade, approving: [.readSelection])
        let ticket = try await next.preview(waiting.ref)
        #expect(ticket.offeredTools.isEmpty && ticket.tools.isEmpty && ticket.catalogRevision == nil)
        try await next.registry.uninstall("fixture_lines")
        let done = try await next.start(ticket, approval: ticket.fullLocalTestGrant)
        #expect(done.value.state == .completed)
        #expect(done.value.approvedTools.isEmpty && done.value.spend.toolCalls == 1)
        #expect(done.value.receipts.first == waiting.value.receipts.first)
        let package = try await next.store.bundle(for: done.ref, includeOutputs: true)
        let restored = try ControlBundle.decode(package.encoded(as: .zip), as: .zip)
        #expect(restored.artifacts.first == before.artifacts.first)
        #expect(restored.tools == before.tools && restored.tools == done.value.toolBindings)
        let frozen = try #require(restored.tools.first)
        #expect(Data(frozen.manifest.utf8) == original)
        #expect(try await db.check().issueCount == 0)
    }

    @Test func mergedPendingToolRequiresReinstallationAndFreshRecoveryApproval() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let engine = ControlScheduler(library: f.library)
        let worker = AgentDefinition(name: "Reader", role: "Read", task: "Locate", tools: ["fixture_lines"])
        let gate = WorkflowNode(name: "Check", kind: .approval, inputIndices: [1])
        let waiting = try await checkpoint(f, engine, worker, [gate, call(worker)])
        let old = try await engine.preview(waiting.ref)
        let archive = f.directory.appendingPathComponent("pending")
        try await f.library.export(to: archive)
        let combined = try await Library.compose(from: [archive, archive], to: f.directory.appendingPathComponent("fork"))
        let host = ControlScheduler(library: combined)
        let catalog = try await host.registry.catalog()
        #expect(!catalog.contains { $0.id == "fixture_lines" })
        let routes = try await combined.migrationCandidates(for: waiting.ref)
        #expect(routes.count == 2)
        await #expect(throws: ControlFailure.stalePreview) { try await host.start(old, approval: old.fullLocalTestGrant) }
        for route in routes {
            #expect(try await host.store.run(route).value.toolBindings == waiting.value.toolBindings)
            await #expect(throws: ControlFailure.toolDenied) { try await host.preview(route) }
        }
        try await host.registry.install(original, approving: [.readSelection])
        for route in routes {
            let ticket = try await host.preview(route)
            #expect(ticket.recovered && ticket.gate?.id == gate.id && ticket.requiredTools.count == 1)
            var incomplete = ticket.fullLocalTestGrant
            incomplete.confirmedRecovery = false
            await #expect(throws: ControlFailure.approvalRequired) { try await host.start(ticket, approval: incomplete) }
            #expect(try await host.store.run(route.object).ref == route)
            let approved = try await host.preview(route)
            let done = try await host.start(approved, approval: approved.fullLocalTestGrant)
            #expect(done.value.state == .completed && done.value.spend.toolCalls == 1)
            #expect(done.value.toolBindings == waiting.value.toolBindings)
        }
        #expect(try await engine.store.run(waiting.id).ref == waiting.ref)
        #expect(try await combined.check().issueCount == 0)
    }

    @Test func possibleLoopReentryRequiresRollbackAndNewApproval() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let engine = ControlScheduler(library: f.library)
        let worker = AgentDefinition(name: "Reader", role: "Read", task: "Locate", tools: ["fixture_lines"])
        let start = WorkflowNode(name: "Start", kind: .map, inputIndices: [1])
        let gate = WorkflowNode(name: "Check", kind: .approval, inputIndices: [1])
        let loop = WorkflowNode(name: "Repeat", kind: .loop, inputIndices: [1], test: .always,
                                loopStart: start.id, iterations: 2)
        let first = try await checkpoint(f, engine, worker, [start, call(worker), gate, loop])
        try await engine.registry.install(upgrade, approving: [.readSelection])
        await #expect(throws: ToolboxError.versionConflict) { try await engine.preview(first.ref) }
        #expect(try await engine.store.run(first.id).ref == first.ref)
        try await engine.registry.rollback("fixture_lines", to: 1, approving: [.readSelection])
        let ticket = try await engine.preview(first.ref)
        #expect(ticket.requiredTools == [ToolGrant(agent: worker.id, tool: "fixture_lines")])
        let second = try await engine.start(ticket, approval: ticket.fullLocalTestGrant)
        #expect(second.value.state == .awaitingApproval && second.value.spend.toolCalls == 2)
        #expect(second.value.steps.allSatisfy { $0.iteration == 2 })
        try await engine.registry.uninstall("fixture_lines")
        let last = try await engine.preview(second.ref)
        #expect(last.tools.isEmpty && last.offeredTools.isEmpty)
        let done = try await engine.start(last, approval: last.fullLocalTestGrant)
        #expect(done.value.state == .completed && done.value.spend.toolCalls == 2)
        let exported = try await engine.store.bundle(for: done.ref, includeOutputs: true)
        #expect(exported.tools == first.value.toolBindings)
    }

    @Test func pendingFixedOrOptionalCallCannotUseAnUpgrade() async throws {
        for optional in [false, true] {
            let f = try await ReviewFixture.make()
            defer { f.close() }
            let engine = ControlScheduler(library: f.library)
            let worker = AgentDefinition(name: "Reader", role: "Read", task: "Locate",
                                         profile: .init(provider: .apple), tools: ["fixture_lines"])
            let gate = WorkflowNode(name: "Check", kind: .approval)
            let after = optional ? WorkflowNode(name: "Review", agentID: worker.id, offerTools: true) : call(worker)
            let waiting = try await checkpoint(f, engine, worker, [gate, after])
            #expect(waiting.value.receipts.isEmpty)
            try await engine.registry.disable("fixture_lines")
            await #expect(throws: ControlFailure.toolDenied) { try await engine.preview(waiting.ref) }
            try await engine.registry.install(upgrade, approving: [.readSelection])
            await #expect(throws: ToolboxError.versionConflict) { try await engine.preview(waiting.ref) }
            #expect(try await engine.store.run(waiting.id).ref == waiting.ref)
        }
    }
}
