import Foundation
import LifeCore
import Testing
@testable import LifeAgent

@Suite("Control Center · actionable human decisions")
struct ControlGateScopeTests {
    @Test func directGateCannotInheritPrivateMemory() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let engine = ControlScheduler(library: f.library)
        let worker = AgentDefinition(name: "Reader", role: "Read", task: "Compare", memory: [f.inputs[1]])
        let first = WorkflowNode(name: "Report", agentID: worker.id, inputIndices: [1])
        let gate = WorkflowNode(name: "Approve", kind: .approval, inputIndices: [])
        let edge = WorkflowEdge(from: first.id, to: gate.id, mapping: .output)
        let graph = try await f.graph([first, gate], edges: [edge], agents: [worker])
        await #expect(throws: ControlFailure.invalidScope) {
            try await engine.request(workflow: graph, inputs: [f.inputs[0]])
        }
        #expect(try await engine.store.runs().isEmpty)

        let request = try await engine.request(workflow: graph, inputs: Array(f.inputs.prefix(2)))
        let ticket = try await engine.preview(request.ref)
        let waiting = try await engine.start(ticket, approval: ticket.fullLocalTestGrant)
        #expect(waiting.value.state == .awaitingApproval)
        let decision = try await engine.preview(waiting.ref)
        let output = try #require(waiting.value.steps.first?.output)
        let source = try await f.library.read(output)
        #expect(decision.gateValues == [source.content.text])
        let done = try await engine.start(decision, approval: decision.fullLocalTestGrant)
        #expect(done.value.state == .completed)
        #expect(done.value.receipts.map(\.kind) == [.comparison, .human])
    }

    @Test func branchSelectionPrecedesGateValidationAndIndependentWorkSurvives() async throws {
        for active in [true, false] {
            let f = try await ReviewFixture.make()
            defer { f.close() }
            let engine = ControlScheduler(library: f.library)
            let worker = AgentDefinition(name: "Reader", role: "Read", task: "Compare", memory: [f.inputs[1]])
            let first = WorkflowNode(name: "Report", agentID: worker.id, inputIndices: [1])
            let condition = WorkflowNode(name: "Route", kind: .condition, inputIndices: [1], test: .equals,
                                         operand: active ? "先试两周" : "unmatched")
            let gate = WorkflowNode(name: "Approve", kind: .approval, inputIndices: [], requireAllInputs: true)
            let independent = WorkflowNode(name: "Independent", kind: .map, inputIndices: [1])
            let graph = try await f.graph([first, condition, gate, independent], edges: [
                .init(from: first.id, to: gate.id, mapping: .count),
                .init(from: condition.id, to: gate.id, route: .whenTrue)
            ], budget: .init(parallelism: 1), agents: [worker])
            let request = try await engine.request(workflow: graph, inputs: [f.inputs[0]])
            let ticket = try await engine.preview(request.ref)
            let result = try await engine.start(ticket, approval: ticket.fullLocalTestGrant)
            let step = try #require(result.value.step(gate.id))
            #expect(result.value.pendingApproval == nil)
            #expect(result.value.step(independent.id)?.state == .completed)
            #expect(step.attempt == 0 && step.output == nil)
            #expect(!result.value.receipts.contains { $0.nodeID == gate.id })
            if active {
                #expect(step.state == .failed && step.error == ControlFailure.invalidScope.rawValue)
                #expect(result.value.state == .partial && result.value.error == step.error)
            } else {
                #expect(step.state == .skipped && step.error == nil)
                #expect(result.value.state == .completed)
            }
            _ = try await engine.store.bundle(for: result.ref, includeOutputs: true)
        }
    }

    @Test func referenceGateChecksWhatTheToolActuallyReturned() async throws {
        for index in [1, 2] {
            let f = try await ReviewFixture.make()
            defer { f.close() }
            let engine = ControlScheduler(library: f.library)
            let worker = AgentDefinition(name: "Reader", role: "Read", task: "Read",
                                         tools: ["lifeos_read"], memory: [f.inputs[1]])
            let first = WorkflowNode(name: "Read", kind: .tool, agentID: worker.id, inputIndices: [1],
                                     tool: "lifeos_read", arguments: #"{"index":\#(index)}"#)
            let gate = WorkflowNode(name: "Approve", kind: .approval, inputIndices: [])
            let graph = try await f.graph([first, gate], edges: [
                .init(from: first.id, to: gate.id, mapping: .references)
            ], agents: [worker])
            let request = try await engine.request(workflow: graph, inputs: [f.inputs[0]])
            let ticket = try await engine.preview(request.ref)
            let saved = try await engine.start(ticket, approval: ticket.fullLocalTestGrant)
            #expect(saved.value.receipts.map(\.kind) == [.tool])
            if index == 1 {
                let decision = try await engine.preview(saved.ref)
                #expect(decision.gateValues == ["先试两周"])
                _ = try await engine.decline(decision)
            } else {
                #expect(saved.value.state == .partial)
                #expect(saved.value.steps.last?.error == ControlFailure.invalidScope.rawValue)
                #expect(saved.value.pendingApproval == nil)
            }
        }
    }

    @Test func exhaustedBudgetCannotCreateAnUnusableDecision() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let engine = ControlScheduler(library: f.library)
        let count = WorkflowNode(name: "Count", kind: .map, inputIndices: [1], transform: .count)
        let gate = WorkflowNode(name: "Approve", kind: .approval, inputIndices: [])
        let graph = try await f.graph([count, gate], edges: [
            .init(from: count.id, to: gate.id, mapping: .output)
        ], budget: .init(maxBytes: "先试两周".utf8.count))
        let request = try await engine.request(workflow: graph, inputs: [f.inputs[0]])
        let ticket = try await engine.preview(request.ref)
        let saved = try await engine.start(ticket, approval: ticket.fullLocalTestGrant)
        #expect(saved.value.state == .partial && saved.value.pendingApproval == nil)
        #expect(saved.value.steps.last?.error == ControlFailure.budgetExceeded.rawValue)
        #expect(saved.value.receipts.map(\.kind) == [.transform])
    }
}
