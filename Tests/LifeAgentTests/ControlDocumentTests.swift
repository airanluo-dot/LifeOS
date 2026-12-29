import Foundation
import LifeCore
import Testing
@testable import LifeAgent

private actor DocumentProbe {
    var requests: [ModelRequest] = []
    let broken: Bool
    init(broken: Bool = false) { self.broken = broken }

    func respond(_ prepared: PreparedModelRequest) throws -> ModelReply {
        requests.append(prepared.request)
        let result: String
        switch prepared.request.format {
        case .json: result = broken ? #"{"topic":1,"topic":"other"}"# : #"{"topic":"Orchids","ignore":"private synthesis"}"#
        case .markdown: result = "## " + (prepared.request.toolResults.first ?? "")
        case .evidence: throw ModelError(.invalidResponse)
        }
        return ModelReply(findings: [], toolCalls: [],
                          usage: ModelUsage(inputTokens: 32, outputTokens: 18, estimated: false, costUSD: 0, costEstimated: true),
                          receipt: Data("synthetic".utf8), document: result)
    }

    nonisolated func scheduler(_ library: Library) -> ControlScheduler {
        ControlScheduler(library: library) { [self] prepared, check, _ in
            try await check()
            return try await respond(prepared)
        }
    }
}

@Suite("General tasks and typed workflow outputs")
struct ControlDocumentTests {
    @Test func aMappingCannotAskForAFieldTheSourceNeverProduces() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let worker = AgentDefinition(name: "Book", role: "Reader", task: "Extract two text fields",
                                     profile: ModelProfile(provider: .apple), outputFormat: .json, jsonKeys: ["excerpt"])
        let node = WorkflowNode(name: "Excerpt", agentID: worker.id, inputIndices: [])
        let missing = WorkflowNode(name: "Missing key", kind: .map, inputIndices: [], operand: "name", transform: .jsonField)
        let edge = WorkflowEdge(from: node.id, to: missing.id, mapping: .output)
        await #expect(throws: ControlFailure.invalidMapping) {
            try await f.graph([node, missing], edges: [edge], agents: [worker])
        }
        for keys in [["!"], ["key", "key"], ["1"], ["这是"], ["a.b"]] {
            var invalid = worker
            invalid.jsonKeys = keys
            #expect(throws: ControlFailure.invalidDefinition) { try invalid.validate() }
        }
        var toolWorker = worker
        toolWorker.tools = ["lifeos_read"]
        var step = node
        step.offerTools = true
        #expect(WorkflowDefinition(name: "Sources", nodes: [step]).lacksSource(for: step, worker: toolWorker))
    }

    @Test func anInstructionCanProduceJSONAndPassOnlyTheSelectedFieldToAnEditor() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let profile = ModelProfile(provider: .apple)
        let a = AgentDefinition(name: "Choose", role: "Botanist", task: "Return a single topic as JSON.",
                                profile: profile, allowed: [], outputFormat: .json, jsonKeys: ["topic", "ignore"])
        let b = AgentDefinition(name: "Format", role: "Writer", task: "Write the provided topic as a heading.",
                                profile: profile, allowed: [], outputFormat: .markdown)
        let plan = WorkflowNode(name: "Draft JSON", agentID: a.id, inputIndices: [])
        let extract = WorkflowNode(name: "Select topic", kind: .map, parentID: plan.id,
                                   inputIndices: [], operand: "topic", transform: .jsonField)
        let write = WorkflowNode(name: "Heading", agentID: b.id, parentID: plan.id, inputIndices: [])
        let edges = [WorkflowEdge(from: plan.id, to: extract.id, mapping: .output),
                     WorkflowEdge(from: extract.id, to: write.id, mapping: .output)]
        let flow = try await f.graph([plan, extract, write], edges: edges, agents: [a, b])
        let service = DocumentProbe()
        let host = service.scheduler(f.library)
        let run = try await host.request(workflow: flow, inputs: [])
        let ticket = try await host.preview(run.ref)
        #expect(ticket.excerpts.isEmpty && ticket.offeredTools.isEmpty)
        let done = try await host.start(ticket, approval: ticket.fullLocalTestGrant)
        #expect(done.value.state == .completed && done.value.outputs.count == 3)
        let calls = await service.requests
        #expect(calls.map(\.format) == [.json, .markdown])
        #expect(calls.map(\.jsonKeys) == [["topic", "ignore"], []])
        #expect(calls.allSatisfy { $0.inputs.isEmpty })
        #expect(calls.last?.toolResults == ["Orchids"])
        let file = try await f.library.read(#require(done.value.outputs.last))
        #expect(file.content.text == "## Orchids")
        #expect(file.content.fields["facts"] == "unverified")
        #expect(file.content.fields["outputFormat"] == "markdown")
        #expect(file.content.links == [done.value.outputs[1]])
        #expect(file.content.fragments.isEmpty)
        #expect(try await f.library.list(kind: "artifact").isEmpty)
        let package = try await host.store.bundle(for: done.ref, includeOutputs: true)
        #expect(try ControlBundle.decode(package.encoded(as: .yaml), as: .yaml) == package)
        let failed = DocumentProbe(broken: true).scheduler(f.library)
        let next = try await failed.request(workflow: flow, inputs: [])
        let again = try await failed.preview(next.ref)
        let outcome = try await failed.start(again, approval: again.fullLocalTestGrant)
        #expect(outcome.value.state == .failed && outcome.value.outputs.isEmpty)
        #expect(outcome.value.steps.map(\.state) == [.failed, .queued, .queued])
        #expect(outcome.value.receipts.count == 1)
    }

    @Test func invalidCombinationsCannotImpersonateACitedReport() throws {
        let source = AgentDefinition(name: "Example", role: "Write", task: "Draft", outputFormat: .markdown)
        #expect(throws: ControlFailure.invalidDefinition) { try source.validate() }
        var json = source
        json.profile = .init(provider: .apple)
        json.outputFormat = .json
        json.verbatimEvidence = true
        #expect(throws: ControlFailure.invalidDefinition) { try json.validate() }
        json.verbatimEvidence = nil
        let task = WorkflowNode(name: "Topic", agentID: json.id)
        let map = WorkflowNode(name: "Findings", kind: .map)
        let invalid = WorkflowDefinition(name: "Bad edge", nodes: [task, map],
                                         edges: [.init(from: task.id, to: map.id, mapping: .findings)])
        #expect(throws: ControlFailure.invalidMapping) { try ControlStore.validate(invalid, agents: [json]) }
    }
}
