import Foundation
import LifeCore
import Testing
@testable import LifeAgent

@Suite("Control Center · receipt byte accounting")
struct ControlReceiptBudgetTests {
    @Test func mixedApprovalsCountOnlyConsumedValuesOnce() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let engine = ControlScheduler(library: f.library)
        let count = WorkflowNode(name: "Count", kind: .map, inputIndices: [1], transform: .count)
        let gate = WorkflowNode(name: "Review", kind: .approval, inputIndices: [2])
        let final = WorkflowNode(name: "Number only", kind: .map, inputIndices: [])
        let edges = [
            WorkflowEdge(from: count.id, to: gate.id, mapping: .output),
            WorkflowEdge(from: count.id, to: final.id, mapping: .output),
            WorkflowEdge(from: gate.id, to: final.id)
        ]
        let sourceBytes = "先试两周".utf8.count
        let gateBytes = "1".utf8.count + "周三晚复习".utf8.count
        let exact = sourceBytes + gateBytes + 1
        for cap in [exact, exact - 1] {
            let graph = try await f.graph([count, gate, final], edges: edges, budget: .init(maxBytes: cap))
            let run = try await engine.request(workflow: graph, inputs: f.inputs)
            let first = try await engine.preview(run.ref)
            let waiting = try await engine.start(first, approval: first.fullLocalTestGrant)
            #expect(waiting.value.state == .awaitingApproval && waiting.value.spend.bytes == sourceBytes)
            let discarded = try await engine.preview(waiting.ref)
            await engine.discard(discarded)
            let next = try await engine.preview(waiting.ref)
            #expect(next.gateValues == ["1", "周三晚复习"])
            #expect(next.run.value.spend.bytes == sourceBytes)
            let saved = try await engine.start(next, approval: next.fullLocalTestGrant)
            let result = saved.value
            if cap == exact {
                #expect(result.state == .completed && result.spend.bytes == exact)
                #expect(result.receipts.map(\.inputBytes) == [sourceBytes, gateBytes, 1])
                #expect(result.steps[2].lineage == [f.inputs[0]])
                let package = try await engine.store.bundle(for: saved.ref, includeOutputs: true)
                #expect(package.artifacts.last?.record.content.text == "1")
            } else {
                #expect(result.state == .partial && result.error == ControlFailure.budgetExceeded.rawValue)
                #expect(result.receipts.map(\.inputBytes) == [sourceBytes, gateBytes])
                #expect(result.steps[2].output == nil)
            }
        }
    }

    @Test func comparisonReadsOriginalsEvenWhenAnAgentHasMappedContext() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let engine = ControlScheduler(library: f.library)
        let worker = AgentDefinition(name: "Reader", role: "Read", task: "Compare")
        let count = WorkflowNode(name: "Count", kind: .map, inputIndices: [1], transform: .count)
        let compare = WorkflowNode(name: "Compare", agentID: worker.id, inputIndices: [2])
        let edge = WorkflowEdge(from: count.id, to: compare.id, mapping: .output)
        let exact = "先试两周周三晚复习".utf8.count
        let graph = try await f.graph([count, compare], edges: [edge], budget: .init(maxBytes: exact), agents: [worker])
        let run = try await engine.request(workflow: graph, inputs: f.inputs)
        let ticket = try await engine.preview(run.ref)
        let done = try await engine.start(ticket, approval: ticket.fullLocalTestGrant)
        #expect(done.value.state == .completed && done.value.spend.bytes == exact)
        #expect(done.value.receipts.last?.inputBytes == "周三晚复习".utf8.count)
        #expect(done.value.steps[1].sources == [f.inputs[1]])
        #expect(done.value.steps[1].lineage == [f.inputs[1], f.inputs[0]])
    }

    @Test func fixedToolDoesNotReceiveOrChargeLoopText() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let engine = ControlScheduler(library: f.library)
        let worker = AgentDefinition(name: "Reader", role: "Read", task: "Read", tools: ["lifeos_read"])
        let args = #"{"index":1}"#
        let tool = WorkflowNode(name: "Read", kind: .tool, agentID: worker.id, inputIndices: [1],
                                tool: "lifeos_read", arguments: args)
        let loop = WorkflowNode(name: "Repeat", kind: .loop, inputIndices: [2], test: .always,
                                loopStart: tool.id, iterations: 2)
        let edge = WorkflowEdge(from: tool.id, to: loop.id)
        let callBytes = "先试两周".utf8.count + args.utf8.count
        let exact = 2 * (callBytes + "周三晚复习".utf8.count)
        let graph = try await f.graph([tool, loop], edges: [edge], budget: .init(maxBytes: exact), agents: [worker])
        let run = try await engine.request(workflow: graph, inputs: f.inputs)
        let ticket = try await engine.preview(run.ref)
        let done = try await engine.start(ticket, approval: ticket.fullLocalTestGrant)
        #expect(done.value.state == .completed && done.value.spend.bytes == exact)
        let calls = done.value.receipts.filter { $0.kind == .tool }
        #expect(calls.map(\.inputBytes) == [callBytes, callBytes])
        #expect(done.value.steps[0].feedback != nil)
        #expect(done.value.steps[0].lineage == [f.inputs[0], f.inputs[1]])
        #expect(done.value.steps[0].sources == [f.inputs[0]])
    }
}
