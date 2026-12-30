import Foundation
import LifeAgent
import LifeCore

extension Sample {
    func review(in database: URL, acceptGate: Bool) async throws -> SavedRun {
        let scheduler = ControlScheduler(library: try Library(at: database))
        let store = scheduler.store
        let pins = try await importSample(in: store.library)
        let registry = scheduler.registry
        let snapshot = try await registry.snapshotCatalog()
        let candidate = try await registry.negotiate(tool, allowing: [.readSelection])
        guard snapshot.ref == nil, candidate.id == toolID, candidate.operationName == "matchingLines",
              candidate.capabilities == [.readSelection] else { throw Check.scope }
        let installed = try await registry.install(tool, approving: [.readSelection], reviewed: snapshot)
        let arguments = #"{"index":1,"query":"[访花]"}"#
        try installed.validateArguments(Data(arguments.utf8), inputCount: 1)

        let environment = AgentEnvironment(spaces: [.study], maxInputBytes: 2048, maxToolRounds: 0)
        let evening = try await store.save(AgentDefinition(
            name: "傍晚记录员", role: "核对访花记录", task: "保留傍晚引文，区分掠过和访花。",
            profile: .init(provider: .source), environment: environment, tools: [toolID], allowed: [pins[0]]))
        let morning = try await store.save(AgentDefinition(
            name: "晨间记录员", role: "核对晨间原话", task: "保留晨间引文，不能由此推算全天。",
            profile: .init(provider: .source), environment: environment, allowed: [pins[1]]))

        let filter = WorkflowNode(name: "提取傍晚访花行", kind: .tool, agentID: evening.id,
                                  inputIndices: [1], tool: toolID, arguments: arguments)
        let duskReview = WorkflowNode(name: "核对傍晚原话", agentID: evening.id, parentID: filter.id,
                                      x: 340, y: 32, inputIndices: [])
        let dawnReview = WorkflowNode(name: "核对晨间原话", agentID: morning.id, x: 340, y: 240, inputIndices: [2])
        let gate = WorkflowNode(name: "确认标记和原话", kind: .approval, x: 670, y: 110, inputIndices: [],
                                instruction: "逐行核对标记及两个时段的原话，再决定是否保存选择。")
        let select = WorkflowNode(name: "按傍晚、晨间保存", kind: .organize, parentID: gate.id,
                                  x: 990, y: 110, inputIndices: [1, 2])
        let graph = WorkflowDefinition(
            name: "分时段复核访花记录", nodes: [filter, duskReview, dawnReview, gate, select],
            edges: [
                WorkflowEdge(from: filter.id, to: duskReview.id, mapping: .references),
                WorkflowEdge(from: filter.id, to: gate.id, mapping: .output),
                WorkflowEdge(from: duskReview.id, to: gate.id, mapping: .findings),
                WorkflowEdge(from: dawnReview.id, to: gate.id, mapping: .findings),
                WorkflowEdge(from: gate.id, to: select.id, mapping: .orderOnly)
            ],
            budget: ControlBudget(maxBytes: 65_536, maxTokens: 0, maxToolCalls: 1, maxModelCalls: 0,
                                  maxCostUSD: 0, parallelism: 2, timeoutSeconds: 90))
        let workflow = try await store.save(graph, using: [evening.ref, morning.ref])
        let id = UUID()
        let request = try await scheduler.request(workflow: workflow.ref, inputs: pins, id: id)

        // 安装成功也不能让晨间记录员借用仅分给傍晚记录员的工具。
        let wrong = try await scheduler.preview(request.ref)
        do {
            let grant = ToolGrant(agent: morning.id, tool: toolID)
            _ = try await scheduler.start(wrong, approval: ControlApproval(read: true, write: true, tools: [grant]))
            throw Check.scope
        } catch ControlFailure.approvalRequired {}

        let ticket = try await scheduler.preview(request.ref)
        let grants: Set<ToolGrant> = [ToolGrant(agent: evening.id, tool: toolID)]
        guard !ticket.usesRemote, !ticket.usesLoopback, !ticket.recovered, ticket.gate == nil,
              ticket.agents.map(\.ref) == [evening.ref, morning.ref], ticket.workflow.ref == workflow.ref,
              ticket.agents.allSatisfy({ $0.value.profile.provider == .source }),
              ticket.excerpts.map(\.ref) == pins, ticket.excerpts.map(\.text) == [dusk, dawn],
              ticket.requiredTools == grants, ticket.offeredTools == grants, ticket.tools == [installed]
        else { throw Check.scope }
        let pending = try await scheduler.start(ticket, approval: ControlApproval(read: true, write: true, tools: grants))
        guard pending.value.state == .awaitingApproval, pending.value.pendingApproval?.id == gate.id,
              pending.value.receipts.count == 3 else { throw Check.receipts }
        try await validateOutputs(pending, in: store.library)
        try await registry.disable(toolID)
        await scheduler.shutdown()

        // 新宿主只能批准当前关口。前面停用的工具保留原回执，不能再授予调用权。
        let next = ControlScheduler(library: try Library(at: database))
        let saved = try await next.store.run(id)
        let fresh = try await next.preview(saved.ref)
        guard saved.ref == pending.ref, fresh.gate == gate, fresh.workflow.ref == workflow.ref,
              fresh.agents.map(\.ref) == [evening.ref, morning.ref],
              fresh.run.value.toolBindings == [try ControlTool(installed)],
              !fresh.usesRemote, !fresh.usesLoopback, !fresh.recovered,
              fresh.excerpts.map(\.ref) == pins, fresh.excerpts.map(\.text) == [dusk, dawn],
              fresh.requiredTools.isEmpty, fresh.offeredTools.isEmpty, fresh.tools.isEmpty,
              fresh.gateValues.contains(where: { $0.contains("17:31") && $0.contains("17:36") })
        else { throw Check.scope }
        if acceptGate {
            let approval = ControlApproval(read: true, write: true, gate: gate.id)
            _ = try await next.start(fresh, approval: approval)
        } else {
            try await next.decline(fresh)
        }
        let final = try await next.store.run(id)
        await next.shutdown()
        guard final.value.receipts.starts(with: pending.value.receipts),
              final.value.state == (acceptGate ? .completed : .cancelled),
              final.value.receipts.count == (acceptGate ? 5 : 3),
              final.value.receipts.allSatisfy({ !$0.external && $0.state == .completed }),
              final.value.spend.toolCalls == 1, final.value.spend.modelCalls == 0,
              (final.value.steps.last?.output != nil) == acceptGate else { throw Check.receipts }
        return final
    }
}
