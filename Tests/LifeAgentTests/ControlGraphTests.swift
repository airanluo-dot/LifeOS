import Foundation
import LifeCore
import Testing
@testable import LifeAgent

extension ControlTicket {
    var fullLocalTestGrant: ControlApproval {
        ControlApproval(read: true, write: true, tools: offeredTools, loopback: usesLoopback,
                        confirmedRecovery: recovered, gate: gate?.id)
    }
}

extension ReviewFixture {
    func study(_ profile: ModelProfile = .init()) async throws -> Reference {
        let store = ControlStore(library: library)
        let package = try ControlBundle.study(profile: profile)
        let preview = try store.reviewImport(package.encoded(as: .json), as: .json)
        return try await store.install(preview).workflows[0]
    }

    func graph(_ nodes: [WorkflowNode], edges: [WorkflowEdge] = [], budget: ControlBudget = .init(),
               agents: [AgentDefinition] = []) async throws -> Reference {
        let store = ControlStore(library: library)
        for agent in agents { try await store.save(agent) }
        return try await store.save(WorkflowDefinition(name: "Test", nodes: nodes, edges: edges, budget: budget)).ref
    }
}

@Suite("Control Center · graph, approvals and data lineage")
struct ControlGraphTests {
    @Test func studyProducesCitedReportAndRestartsAtGate() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let first = ControlScheduler(library: f.library)
        let graph = try await f.study()
        let request = try await first.request(workflow: graph, inputs: f.inputs)
        let ticket = try await first.preview(request.ref)
        #expect(ticket.excerpts.map(\.text) == ["先试两周", "周三晚复习", "我决定每周三晚长期复习"])
        #expect(ticket.requiredTools.map(\.tool) == ["lifeos_search"])
        let waiting = try await first.start(ticket, approval: ticket.fullLocalTestGrant)
        #expect(waiting.value.state == .awaitingApproval)
        #expect(waiting.value.steps.map(\.state) == [.completed, .completed, .completed, .completed,
                                                     .skipped, .awaitingApproval, .queued, .queued])
        #expect(waiting.value.spend.toolCalls == 1)
        #expect(waiting.value.spend.modelCalls == 0)
        #expect(waiting.value.outputs.count == 4)
        #expect(waiting.value.steps[2].sources == [f.inputs[0], f.inputs[2]])
        #expect(waiting.value.steps[3].sources == [f.inputs[1], f.inputs[2]])
        await first.shutdown()
        let db = try Library(at: f.directory.appendingPathComponent("library.sqlite"))
        let next = ControlScheduler(library: db)
        let gate = try await next.preview(waiting.ref)
        #expect(gate.gateValues.count == 2)
        #expect(gate.requiredTools.isEmpty && gate.offeredTools.isEmpty)
        #expect(gate.priorOutputs.count == 4)
        let done = try await next.start(gate, approval: gate.fullLocalTestGrant)
        #expect(done.value.state == .completed)
        #expect(done.value.attempt == 2)
        #expect(done.value.spend.toolCalls == 1)
        #expect(done.value.steps.map(\.attempt) == [1, 1, 1, 1, 0, 1, 1, 1])
        let report = try await db.read(#require(done.value.steps[6].output))
        #expect(report.kind == "artifact")
        #expect(report.content.links.prefix(3) == f.inputs[...])
        #expect(!report.content.text.contains("NEVER DISCLOSE"))
        let fragment = try #require(report.content.fragments.first)
        let citations = try FindingIndex.sources(for: report.ref(fragment.id), in: report)
        #expect(!citations.isEmpty)
        #expect(Set(citations).isSubset(of: f.inputs))
        let selection = try await db.read(#require(done.value.steps[7].output))
        #expect(selection.kind == "selection")
        #expect(selection.content.links == f.inputs)
        let duplicate = try await next.request(workflow: graph, inputs: f.inputs, id: request.id)
        #expect(duplicate.ref == done.ref)
        await #expect(throws: ControlFailure.duplicate) {
            try await next.request(workflow: graph, inputs: Array(f.inputs.reversed()), id: request.id)
        }
        let logs = try await next.store.history(of: done.ref)
        #expect(logs.count > done.value.receipts.count)
        #expect(logs.contains(where: { $0.value.steps[5].state == .awaitingApproval }))
        #expect(try await db.check().issueCount == 0)
    }

    @Test func importCopiesDefinitionsAndLeavesRunsInertAcrossFormats() async throws {
        let f = try await ReviewFixture.make()
        let target = try await ReviewFixture.make()
        defer { f.close(); target.close() }
        let store = ControlStore(library: target.library)
        let engine = ControlScheduler(library: f.library)
        let workflow = try await f.study()
        let run = try await engine.request(workflow: workflow, inputs: f.inputs)
        let ticket = try await engine.preview(run.ref)
        let gate = try await engine.start(ticket, approval: ticket.fullLocalTestGrant)
        let package = try await engine.store.bundle(for: gate.ref, includeOutputs: true)
        #expect(package.tools.count == 1)
        #expect(package.artifacts.count == 4)
        for format in ExchangeFormat.allCases {
            let data = try package.encoded(as: format)
            let preview = try store.reviewImport(data, as: format)
            #expect(preview.bundle == package)
            let added = try await store.install(preview)
            #expect(added.agents.count == 3)
            #expect(added.workflows.count == 1)
            #expect(added.workflows.first?.object != workflow.object)
            let graph = try await store.workflow(added.workflows[0])
            #expect(graph.links == added.agents)
            #expect(try await store.bundle(for: added.archive) == package)
            #expect(try await target.library.original(added.archive) == data)
        }
        #expect(try await store.runs().isEmpty)
        #expect(try await store.workflows().count == 5)
        #expect(try await store.agents().count == 15)
        #expect(try await target.library.check().issueCount == 0)
    }

    @Test func copySwitchAndRebindCannotReuseAPreview() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let scheduler = ControlScheduler(library: f.library)
        let store = scheduler.store
        let editor = AgentDefinition(name: "A", role: "review", task: "inspect", allowed: [f.inputs[0]])
        let a = try await store.save(editor)
        var copy = editor.copy(named: "B")
        copy.memory = [f.inputs[0]]
        let b = try await store.save(copy)
        #expect(b.id != a.id)
        let graph = WorkflowDefinition(name: "Pinned", nodes: [WorkflowNode(name: "Review", agentID: a.id)])
        let saved = try await store.save(graph)
        await #expect(throws: ControlFailure.invalidScope) {
            try await scheduler.request(workflow: saved.ref, inputs: f.inputs)
        }
        let run = try await scheduler.request(workflow: saved.ref, inputs: [f.inputs[0]])
        let ticket = try await scheduler.preview(run.ref)
        var changed = editor
        changed.profile = .init(provider: .apple)
        let revised = try await store.save(changed, replacing: a.ref)
        #expect(try await store.agent(a.ref).value.profile.provider == .source)
        await #expect(throws: LibraryError.conflict) {
            try await scheduler.start(ticket, approval: ticket.fullLocalTestGrant)
        }
        await #expect(throws: ControlFailure.stalePreview) {
            try await store.save(graph, replacing: saved.ref, using: [a.ref])
        }
        let updated = try await store.save(graph, replacing: saved.ref, using: [revised.ref])
        #expect(updated.links == [revised.ref])
        let preview = try store.reviewImport(try await store.bundle(for: b.ref).encoded(as: .yaml), as: .yaml)
        let installed = try await store.install(preview)
        let inert = try await store.agent(installed.agents[0])
        #expect(!inert.value.enabled)
        #expect(inert.value.allowed == [])
        #expect(inert.value.memory.isEmpty)
        #expect(try await store.agent(b.ref).value.memory == [f.inputs[0]])
    }

    @Test func scopeIsNotWidenedByMappingsOrHiddenMemory() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let source = AgentDefinition(name: "Source", role: "review", task: "inspect", memory: [f.inputs[1]])
        let receiver = AgentDefinition(name: "Receiver", role: "review", task: "inspect",
                                       allowed: [f.inputs[0]])
        let a = WorkflowNode(name: "A", agentID: source.id)
        let b = WorkflowNode(name: "B", agentID: receiver.id, parentID: a.id)
        let workflow = try await f.graph([a, b], edges: [WorkflowEdge(from: a.id, to: b.id, mapping: .output)],
                                         agents: [source, receiver])
        let scheduler = ControlScheduler(library: f.library)
        let requested = try await scheduler.request(workflow: workflow, inputs: [f.inputs[0]])
        let ticket = try await scheduler.preview(requested.ref)
        #expect(ticket.excerpts.map(\.ref) == Array(f.inputs.prefix(2)))
        let run = try await scheduler.start(ticket, approval: ticket.fullLocalTestGrant)
        #expect(run.value.state == .partial)
        #expect(run.value.steps[1].error == ControlFailure.invalidScope.rawValue)
        #expect(run.value.receipts.count == 1)
        var bad = source.copy(named: "C")
        bad.memory = [f.secret.ref]
        let unsafe = bad
        await #expect(throws: LibraryError.unavailable) { try await scheduler.store.save(unsafe) }
    }

    @Test func mixedReferenceTextAndCountRespectTheReviewedOrder() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let scheduler = ControlScheduler(library: f.library)
        let a = WorkflowNode(name: "One", kind: .map, inputIndices: [1])
        let b = WorkflowNode(name: "Two", kind: .map, inputIndices: [2])
        let c = WorkflowNode(name: "Number", kind: .map, inputIndices: [1, 2])
        let gate = WorkflowNode(name: "Mixed", kind: .approval, inputIndices: [1, 3])
        let saved = try await f.graph([a, b, c, gate], edges: [
            WorkflowEdge(from: b.id, to: gate.id, mapping: .output),
            WorkflowEdge(from: a.id, to: gate.id, mapping: .references),
            WorkflowEdge(from: c.id, to: gate.id, mapping: .count)
        ])
        let asked = try await scheduler.request(workflow: saved, inputs: f.inputs)
        let preview = try await scheduler.preview(asked.ref)
        let opened = try await scheduler.start(preview, approval: preview.fullLocalTestGrant)
        let review = try await scheduler.preview(opened.ref)
        let excerpts = try await f.library.projected(ScopedSelection(f.inputs, spaces: ControlPlan.spaces))
        #expect(review.gateValues == [excerpts[1].text, excerpts[0].text, "2", excerpts[2].text])
        _ = try await scheduler.decline(review)
    }

    @Test func aDataEdgeCannotBypassARequiredBranch() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let host = ControlScheduler(library: f.library)
        let data = WorkflowNode(name: "Input", kind: .map, inputIndices: [1])
        let route = WorkflowNode(name: "Review", kind: .condition, inputIndices: [2], test: .contains, operand: "unmatched")
        let broad = WorkflowNode(name: "Merge alternatives", kind: .map, inputIndices: [])
        let strict = WorkflowNode(name: "Both required", kind: .map, inputIndices: [], requireAllInputs: true)
        let inverse = WorkflowNode(name: "Inverse", kind: .map, inputIndices: [], requireAllInputs: true)
        let children = [broad, strict, inverse]
        let edges: [WorkflowEdge] = children.flatMap { child in
            [WorkflowEdge(from: data.id, to: child.id, mapping: .output),
             WorkflowEdge(from: route.id, to: child.id, route: child.id == inverse.id ? .whenFalse : .whenTrue)]
        }
        let graph = try await f.graph([data, route] + children, edges: edges)
        let run = try await host.request(workflow: graph, inputs: f.inputs)
        let ticket = try await host.preview(run.ref)
        let done = try await host.start(ticket, approval: ticket.fullLocalTestGrant)
        #expect(done.value.state == .completed)
        #expect(done.value.steps.map(\.state) == [.completed, .completed, .completed, .skipped, .completed])
        #expect(!done.value.receipts.contains { $0.nodeID == strict.id })
        let export = try await host.store.bundle(for: done.ref, includeOutputs: true)
        let checked = try ControlBundle.decode(export.encoded(as: .zip), as: .zip)
        #expect(export == checked)
        var forged = checked
        forged.workflows[0].nodes[2].requireAllInputs = true
        let invalid = forged
        #expect(throws: ControlFailure.invalidExchange) { try invalid.validate() }
    }

    @Test func rejectIgnoredMappingsAndMissingSourceBeforeSaving() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let worker = AgentDefinition(name: "Review", role: "reader", task: "read", tools: ["lifeos_read"])
        let start = WorkflowNode(name: "First", kind: .map)
        let review = WorkflowNode(name: "Evidence", agentID: worker.id, inputIndices: [])
        let fixed = WorkflowNode(name: "Fixed", kind: .tool, agentID: worker.id, inputIndices: [],
                                 tool: "lifeos_read", arguments: #"{"index":1}"#)
        let collect = WorkflowNode(name: "Selection", kind: .organize, inputIndices: [])
        let store = ControlStore(library: f.library)
        try await store.save(worker)
        for node in [fixed, collect] {
            for mapping in [DataMapping.output, .count] {
                let bad = WorkflowDefinition(name: "Ignored", nodes: [start, node],
                    edges: [.init(from: start.id, to: node.id, mapping: mapping)])
                #expect(throws: ControlFailure.invalidMapping) { try bad.validate() }
            }
        }
        for node in [review, fixed, collect] {
            let graph = WorkflowDefinition(name: "Missing", nodes: [start, node])
            await #expect(throws: ControlFailure.invalidScope) { try await store.save(graph) }
            var linked = graph
            linked.edges = [.init(from: start.id, to: node.id, mapping: .references)]
            _ = try await store.save(linked)
        }
    }

    @Test func loopFeedbackIsBoundedAndBranchesSkipTheirChildren() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let a = WorkflowNode(name: "Map", kind: .map, transform: .uniqueLines)
        let loop = WorkflowNode(name: "Repeat", kind: .loop, inputIndices: [], test: .always,
                                loopStart: a.id, iterations: 3)
        let test = WorkflowNode(name: "Contains", kind: .condition, inputIndices: [], test: .contains, operand: "两周")
        let trueNode = WorkflowNode(name: "Yes", kind: .map, inputIndices: [], transform: .firstLine)
        let falseNode = WorkflowNode(name: "No", kind: .map)
        let edges = [WorkflowEdge(from: a.id, to: loop.id, mapping: .output),
                     WorkflowEdge(from: loop.id, to: test.id, mapping: .output),
                     WorkflowEdge(from: test.id, to: trueNode.id, route: .whenTrue, mapping: .output),
                     WorkflowEdge(from: test.id, to: falseNode.id, route: .whenFalse)]
        let graph = try await f.graph([a, loop, test, trueNode, falseNode], edges: edges)
        let engine = ControlScheduler(library: f.library)
        let request = try await engine.request(workflow: graph, inputs: Array(f.inputs.prefix(2)))
        let ticket = try await engine.preview(request.ref)
        let done = try await engine.start(ticket, approval: ticket.fullLocalTestGrant)
        #expect(done.value.state == .completed)
        #expect(done.value.steps.map(\.iteration) == [3, 3, 1, 1, 1])
        #expect(done.value.steps.map(\.attempt) == [3, 3, 1, 1, 0])
        #expect(done.value.outputs.count == 8)
        #expect(done.value.steps.last?.state == .skipped)
        #expect(try await f.library.read(#require(done.value.steps[3].output)).content.text == "true")
        let cyclic = WorkflowDefinition(name: "Cycle", nodes: [a, loop], edges: [edges[0], WorkflowEdge(from: loop.id, to: a.id)])
        #expect(throws: ControlFailure.invalidGraph) { try cyclic.validate() }
        let bypass = WorkflowDefinition(name: "Bypass", nodes: [a, loop, test], edges: [edges[0], WorkflowEdge(from: a.id, to: test.id)])
        #expect(throws: ControlFailure.invalidLoop) { try bypass.validate() }
    }

    @Test func missingToolGrantAndDeclineAreTerminalForThatPreview() async throws {
        let f = try await ReviewFixture.make()
        defer { f.close() }
        let graph = try await f.study()
        let engine = ControlScheduler(library: f.library)
        let request = try await engine.request(workflow: graph, inputs: f.inputs)
        let ticket = try await engine.preview(request.ref)
        await #expect(throws: ControlFailure.approvalRequired) {
            try await engine.start(ticket, approval: ControlApproval(read: true, write: true))
        }
        await #expect(throws: ControlFailure.stalePreview) {
            try await engine.start(ticket, approval: ticket.fullLocalTestGrant)
        }
        let next = try await engine.preview(request.ref)
        let cancelled = try await engine.decline(next)
        #expect(cancelled.value.state == .cancelled)
        #expect(cancelled.value.receipts.isEmpty)
        await #expect(throws: ControlFailure.blocked) { try await engine.preview(cancelled.ref) }
    }
}
