import Foundation
import LifeAgent
import LifeCore
import Testing
@testable import LifeWorkspace

@Suite("Native workflow draft")
struct WorkflowDraftTests {
    @Test func onlyExplicitToolStepsKeepArguments() throws {
        let unused = WorkflowNode(name: "Change", kind: .map, tool: "lifeos_read", arguments: #"{"index":3}"#)
        let agent = WorkflowNode(name: "Review", kind: .agent, agentID: UUID(), tool: "lifeos_read",
                                 arguments: #"{"index":1}"#, offerTools: true)
        let read = WorkflowNode(name: "Read", kind: .tool, agentID: agent.agentID,
                                tool: "lifeos_read", arguments: #"{"index":2}"#)
        var draft = WorkflowDraft(WorkflowDefinition(name: "Draft", nodes: [unused]))
        #expect(draft.node(unused.id)?.arguments == "{}")
        draft.add(agent)
        draft.add(read)
        draft.update(agent)
        #expect(draft.node(agent.id)?.tool == "")
        #expect(draft.node(agent.id)?.arguments == "{}")
        #expect(draft.node(agent.id)?.offerTools == true)
        #expect(draft.node(read.id)?.tool == read.tool)
        #expect(draft.node(read.id)?.arguments == read.arguments)
        try draft.value.validate()
    }

    @Test func connectionsAndBranchesUseIdentityEvenWhenNamesMatch() throws {
        var draft = WorkflowDraft(WorkflowDefinition(name: "条件", nodes: []))
        let a = WorkflowNode(name: "same", kind: .condition, test: .contains, operand: "两周")
        let b = WorkflowNode(name: "same", kind: .approval, instruction: "复核范围")
        let c = WorkflowNode(name: "same", kind: .map, transform: .count)
        let d = WorkflowNode(name: "same", kind: .organize)
        for node in [a, b, c, d] { #expect(draft.add(node) == node.id) }
        let point = WorkflowDraft.rect(try #require(draft.node(b.id))).origin
        #expect(draft.destination(at: point, from: a.id)?.id == b.id)
        #expect(draft.connect(from: a.id, to: b.id, route: .whenTrue, mapping: .references) != nil)
        #expect(draft.destination(at: point, from: a.id) == nil)
        #expect(draft.connect(from: a.id, to: b.id, route: .whenFalse) == nil)
        #expect(draft.connect(from: a.id, to: c.id, route: .whenFalse) != nil)
        #expect(draft.connect(from: b.id, to: d.id, route: .whenTrue) == nil)
        #expect(draft.connect(from: b.id, to: d.id, mapping: .findings) == nil)
        #expect(draft.connect(from: b.id, to: d.id) != nil)
        #expect(draft.connect(from: c.id, to: d.id) != nil)
        #expect(draft.connect(from: d.id, to: a.id) == nil)
        #expect(draft.connect(from: a.id, to: a.id) == nil)
        #expect(draft.ancestors(of: d.id).map(\.id) == [a.id, b.id, c.id])
        #expect(draft.destinations(from: d.id).isEmpty)
        #expect(Set(draft.value.nodes.map { draft.displayName($0) }).count == 4)
        try draft.value.validate()
        let before = draft.value
        let lastInput = try #require(before.edges.last)
        draft.moveInput(lastInput, by: 1)
        #expect(draft.value == before)
        draft.moveInput(lastInput, by: -1)
        #expect(draft.value.edges.filter { $0.to == d.id }.map(\.from) == [c.id, b.id])
        #expect(draft.value.edges.prefix(2).elementsEqual(before.edges.prefix(2)))
        draft.undo()
        #expect(draft.value == before)
        draft.arrange()
        #expect(draft.value.edges == before.edges)
        #expect(draft.node(b.id)?.x == draft.node(c.id)?.x)
        #expect(draft.node(b.id)?.y != draft.node(c.id)?.y)
        let start = try #require(draft.node(a.id))
        let middle = try #require(draft.node(b.id))
        #expect(start.x < middle.x)
        draft.undo()
        #expect(draft.value == before)
        draft.redo()
        #expect(draft.value != before)
        try draft.value.validate()
    }

    @Test func removingDependencyDetachesOnlyLostParentsAndLoops() throws {
        let agent = AgentDefinition(name: "Author", role: "整理", task: "复核")
        let a = WorkflowNode(name: "Root", agentID: agent.id, inputIndices: [3, 1])
        let b = WorkflowNode(name: "Child", agentID: agent.id)
        let c = WorkflowNode(name: "Repeat", kind: .loop, test: .always, iterations: 3)
        var draft = WorkflowDraft(WorkflowDefinition(name: "Synthetic", nodes: [a]))
        #expect(draft.add(b, after: a.id, child: true, mapping: .findings) == b.id)
        #expect(draft.node(b.id)?.parentID == a.id)
        #expect(draft.node(b.id)?.inputIndices == [])
        #expect(draft.add(c, after: b.id, mapping: .output) == c.id)
        #expect(draft.node(c.id)?.loopStart == b.id)
        var gate = try #require(draft.node(c.id))
        gate.loopStart = a.id
        draft.update(gate)
        try draft.value.validate()
        let previous = draft.value
        draft.selection = .edge(previous.edges[0].id)
        draft.removeSelection()
        #expect(draft.node(b.id)?.parentID == nil)
        #expect(draft.node(c.id)?.loopStart == nil)
        #expect(throws: ControlFailure.self) { try draft.value.validate() }
        draft.undo()
        #expect(draft.value == previous)
        draft.selection = .node(b.id)
        draft.removeSelection()
        #expect(draft.value.edges.isEmpty)
        #expect(draft.selectedNode == nil)
        draft.undo()
        #expect(draft.selectedNode?.id == b.id)
        #expect(draft.value == previous)
        try draft.value.validate()
    }

    @Test func boundsTextUndoAndPortableLayout() throws {
        var node = WorkflowNode(name: "A", kind: .approval)
        var draft = WorkflowDraft(WorkflowDefinition(name: "Shared", nodes: [node]))
        let original = draft.value
        for title in ["AB", "ABC", "ABCD"] {
            node.name = title
            draft.update(node)
        }
        draft.undo()
        #expect(draft.value == original)
        #expect(!draft.canUndo)
        draft.redo()
        #expect(draft.node(node.id)?.name == "ABCD")
        draft.undo()
        draft.move(node.id, by: CGSize(width: -1_000, height: 500_000))
        #expect(draft.selectedNode?.x == 0)
        #expect(draft.selectedNode?.y == 100_000)
        #expect(!draft.canRedo)
        let limit = draft.value
        draft.move(node.id, by: CGSize(width: Double.infinity, height: Double.nan))
        #expect(draft.value == limit)
        draft.arrange()
        try draft.value.validate()
        let roundTrip = try JSONDecoder().decode(WorkflowDefinition.self, from: JSONEncoder().encode(draft.value))
        #expect(roundTrip == draft.value)
        #expect(roundTrip.nodes.first?.id == original.nodes.first?.id)
    }

    @Test func maximumGraphHasDistinctPositionsAndOneMovementPerUndo() throws {
        var draft = WorkflowDraft(WorkflowDefinition(name: "Many branches", nodes: []))
        for _ in 0..<128 { #expect(draft.add(WorkflowNode(name: "Check", kind: .approval)) != nil) }
        #expect(!draft.canAdd)
        #expect(draft.add(WorkflowNode(name: "Extra", kind: .approval)) == nil)
        for (i, node) in draft.value.nodes.enumerated() {
            let rect = WorkflowDraft.rect(node)
            #expect(!draft.value.nodes.prefix(i).contains { rect.intersects(WorkflowDraft.rect($0)) })
        }
        draft.arrange()
        try draft.value.validate()
        #expect(Set(draft.value.nodes.map(\.y)).count == 128)
    }

    @Test func toolInspectorRequiresAnAvailableWorkerAndValidJSON() throws {
        let tools = ToolRegistry.builtins
        let agent = AgentDefinition(name: "Reader", role: "read", task: "read", tools: tools.map(\.id))
        for tool in tools {
            var node = WorkflowNode(name: tool.name, kind: .tool, agentID: agent.id,
                                    tool: tool.id, arguments: tool.editorArguments)
            #expect(node.editorIssue(agents: [agent], tools: tools) == nil)
            #expect(node.editorIssue(agents: [agent], tools: []) != nil)
            #expect(node.editorIssue(agents: [], tools: tools) != nil)
            for invalid in [#"{"index":0}"#, #"{"index":1,"index":2}"#, #"{"index":true}"#, "[]", "[[["] {
                node.arguments = invalid
                #expect(node.editorIssue(agents: [agent], tools: tools) != nil)
            }
        }
        let asking = WorkflowNode(name: "Read", agentID: agent.id, offerTools: true)
        #expect(asking.editorIssue(agents: [agent], tools: tools) != nil)
        var model = agent
        model.profile = ModelProfile(provider: .apple)
        #expect(asking.editorIssue(agents: [model], tools: tools) == nil)
        #expect(asking.editorIssue(agents: [model], tools: Array(tools.dropFirst())) != nil)
    }

    @Test func changingOutputFormatKeepsTheWireVisibleUntilCorrected() throws {
        var agent = AgentDefinition(name: "Author", role: "Review", task: "Review", profile: .init(provider: .apple))
        let start = WorkflowNode(name: "Review", agentID: agent.id)
        let end = WorkflowNode(name: "Approve", kind: .approval)
        let edge = WorkflowEdge(from: start.id, to: end.id, mapping: .findings)
        #expect(edge.mappingIssue(from: start, agents: [agent]) == nil)
        var draft = WorkflowDraft(WorkflowDefinition(name: "Test", nodes: [start, end], edges: [edge]))
        draft.selection = .edge(edge.id)
        for format in [AgentOutputFormat.markdown, .json] {
            agent.outputFormat = format
            #expect(edge.mappingIssue(from: start, agents: [agent]) != nil)
            var corrected = edge
            corrected.mapping = .output
            draft.update(corrected)
            #expect(draft.selectedEdge == corrected)
            #expect(corrected.mappingIssue(from: start, agents: [agent]) == nil)
            draft.undo()
            #expect(draft.selectedEdge == edge)
        }
    }

    /// The same graph built by the first-use instructions, in a fresh library.
    /// Exercise the host's real gate, committed selection, and portable receipt.
    @Test func saveRunReviewAndRestoreWorkflowWithoutModelOrNetwork() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Workflow-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = try Library(at: folder.appendingPathComponent("Test.sqlite"))
        let input = try await library.commit([
            .create(kind: "note", content: Content(title: "A", text: "周一\n周三")),
            .create(kind: "note", content: Content(title: "B", text: "周三\n周五"))
        ], reason: "fixture")
        let scheduler = ControlScheduler(library: library)
        var draft = WorkflowDraft(WorkflowDefinition(name: "复核学习资料", nodes: []))
        let gate = WorkflowNode(name: "确认摘录", kind: .approval, inputIndices: [], instruction: "核准吗？")
        let map = WorkflowNode(name: "摘录去重", kind: .map, inputIndices: [2, 1], transform: .uniqueLines)
        let collect = WorkflowNode(name: "本周计划", kind: .organize, inputIndices: [])
        draft.add(gate)
        draft.add(map)
        draft.add(collect)
        draft.connect(from: map.id, to: gate.id, mapping: .output)
        draft.connect(from: gate.id, to: collect.id, mapping: .references)
        draft.arrange()
        try draft.value.validate()
        let stored = try await scheduler.store.save(draft.value)
        let request = try await scheduler.request(workflow: stored.ref, inputs: input.map(\.ref))
        let first = try await scheduler.preview(request.ref)
        #expect(first.assignments[map.id] == [input[1].ref, input[0].ref])
        #expect(first.assignments[gate.id] == [])
        let paused = try await scheduler.start(first, approval: ControlApproval(read: true, write: true))
        #expect(paused.value.state == .awaitingApproval)
        #expect(paused.value.step(collect.id)?.output == nil)
        let second = try await scheduler.preview(paused.ref)
        #expect(second.gate?.id == gate.id)
        #expect(second.gateValues == ["周三\n周五\n周一"])
        let approved = ControlApproval(read: true, write: true, gate: gate.id)
        let finished = try await scheduler.start(second, approval: approved)
        #expect(finished.value.state == .completed)
        #expect(finished.value.spend.modelCalls == 0)
        #expect(finished.value.spend.toolCalls == 0)
        let pin = try #require(finished.value.step(collect.id)?.output)
        let result = try await library.read(pin)
        #expect(result.kind == "selection")
        #expect(result.content.title == collect.name)
        #expect(result.content.links.prefix(2).elementsEqual([input[1].ref, input[0].ref]))
        let bundle = try await scheduler.store.bundle(for: finished.ref, includeOutputs: true)
        #expect(bundle.workflows == [draft.value])
        #expect(bundle.runs == [finished.value])
        #expect(bundle.artifacts.map(\.record.ref) == finished.value.outputs)
        let restored = try ControlBundle.decode(bundle.encoded(as: .zip), as: .zip)
        #expect(restored == bundle)
        await scheduler.shutdown()
    }
}
