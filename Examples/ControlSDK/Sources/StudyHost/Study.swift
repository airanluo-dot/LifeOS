import Foundation
import LifeAgent
import LifeCore

/// This declaration is data. Only the compiled host has access to Library.
struct Study {
    static let manifest = Data("""
    {
      "format":"org.lifeos.tool", "api":1, "schema":1, "version":1,
      "id":"org_example_trial_count", "name":"统计试行期限",
      "operation":"countOccurrences", "caseSensitive":true,
      "capabilities":["readSelection"]
    }
    """.utf8)

    let inputs: [Reference]
    let workflow: SavedWorkflow
    let tool: ToolDefinition
    let catalog: Reference
    let grant: ToolGrant
    let gate: WorkflowNode

    static func make(in scheduler: ControlScheduler, automatic: Bool) async throws -> Study {
        let store = scheduler.store
        let sample = try await SampleLibrary.populate(store.library)
        guard let audio = sample.first(where: { $0.kind == "audio" }),
              let pdf = sample.first(where: { $0.kind == "pdf" }),
              audio.content.fragments.count == 2, let area = pdf.content.fragments.first
        else { throw HostError.fixture }
        // The two clips have the same words. Pin the second recording by fragment ID.
        let clip = audio.ref(audio.content.fragments[1].id)
        let page = pdf.ref(area.id)
        let registry = scheduler.registry
        let snapshot = try await registry.snapshotCatalog()
        let declaration = try await registry.negotiate(manifest, allowing: [.readSelection])
        guard snapshot.ref == nil, declaration.capabilities == [.readSelection],
              declaration.operationName == "countOccurrences" else { throw HostError.scope }
        let installation = ["id": declaration.id, "name": declaration.name, "version": String(declaration.version),
                            "operation": declaration.operationName, "capability": "readSelection", "sha256": digest(manifest)]
        guard try StudyHost.accept("仅在新示例库安装以下只读工具", details: installation, automatic: automatic)
        else { throw HostError.declined }
        let tool = try await registry.install(manifest, approving: [.readSelection], reviewed: snapshot)
        guard let catalog = try await registry.checkpoint() else { throw HostError.scope }

        let environment = AgentEnvironment(spaces: [.study], maxInputBytes: 4096, maxToolRounds: 0)
        let duration = try await store.save(AgentDefinition(
            name: "期限复核员", role: "核对录音引文", task: "检查试行措辞",
            profile: .init(provider: .source), environment: environment, tools: [tool.id], allowed: [clip]))
        let calendar = try await store.save(AgentDefinition(
            name: "日程复核员", role: "核对计划摘录", task: "保留原定日程的引证",
            profile: .init(provider: .source), environment: environment, allowed: [page]))

        let count = WorkflowNode(name: "统计两周", kind: .tool, agentID: duration.id, inputIndices: [1],
                                 tool: tool.id, arguments: #"{"index":1,"query":"两周"}"#)
        let first = WorkflowNode(name: "复核期限", agentID: duration.id, parentID: count.id,
                                 x: 340, y: 24, inputIndices: [])
        let second = WorkflowNode(name: "复核日程", agentID: calendar.id, x: 340, y: 238, inputIndices: [2])
        let gate = WorkflowNode(name: "人工复核", kind: .approval, x: 660, y: 130, inputIndices: [],
                                instruction: "核对两份报告和原始引文，决定是否整理资料。")
        let collect = WorkflowNode(name: "整理获批引文", kind: .organize, parentID: gate.id,
                                   x: 980, y: 130, inputIndices: [])
        let graph = WorkflowDefinition(
            name: "试行计划", nodes: [count, first, second, gate, collect],
            edges: [
                WorkflowEdge(from: count.id, to: first.id, mapping: .references),
                WorkflowEdge(from: first.id, to: gate.id, mapping: .findings),
                WorkflowEdge(from: second.id, to: gate.id, mapping: .findings),
                WorkflowEdge(from: gate.id, to: collect.id, mapping: .references)
            ],
            budget: ControlBudget(maxBytes: 65_536, maxTokens: 0, maxToolCalls: 1, maxModelCalls: 0,
                                  maxCostUSD: 0, parallelism: 2, timeoutSeconds: 90))
        let workflow = try await store.save(graph, using: [duration.ref, calendar.ref])
        return Study(inputs: [clip, page], workflow: workflow, tool: tool, catalog: catalog,
                     grant: ToolGrant(agent: duration.id, tool: tool.id), gate: gate)
    }

    /// A synthetic batch may approve only this fresh graph and these exact inputs.
    /// Reopening never transfers the previous ticket or the first step's grant.
    func execute(_ run: SavedRun, in scheduler: ControlScheduler, atGate: Bool,
                 automatic: Bool) async throws -> SavedRun {
        // The completed tool is historical provenance only. The gate cannot
        // invoke it and must not require an active catalog or a fresh grant.
        let history: [ControlTool] = atGate ? [try ControlTool(tool)] : []
        let ticket = try await scheduler.preview(run.ref)
        let required: Set<ToolGrant> = atGate ? [] : [grant]
        guard !ticket.recovered, !ticket.usesRemote, !ticket.usesLoopback,
              ticket.workflow.ref == workflow.ref, ticket.agents.map(\.ref) == workflow.links,
              ticket.agents.allSatisfy({ $0.value.profile.provider == .source }),
              ticket.run.value.inputs == inputs, ticket.excerpts.map(\.ref) == inputs,
              ticket.excerpts.map(\.text) == ["先试两周", "周三晚复习"],
              ticket.run.value.toolBindings == history,
              ticket.tools == (atGate ? [] : [tool]), ticket.catalogRevision == (atGate ? nil : catalog),
              ticket.requiredTools == required, ticket.offeredTools == required,
              ticket.gate == (atGate ? gate : nil)
        else { await scheduler.discard(ticket); throw HostError.scope }

        struct Review: Encodable {
            let run: String
            let catalog: String?
            let historicalBindings: [ControlTool]
            let expires: String
            let agents: [AgentDefinition]
            let graph: WorkflowDefinition
            let inputs: [Excerpt]
            let grants: [ToolGrant]
            let gateValues: [String]
        }
        let review = Review(run: run.ref.url.absoluteString, catalog: ticket.catalogRevision?.url.absoluteString,
                            historicalBindings: history,
                            expires: ISO8601DateFormatter().string(from: ticket.expires),
                            agents: ticket.agents.map(\.value), graph: ticket.workflow.value,
                            inputs: ticket.excerpts, grants: Array(required), gateValues: ticket.gateValues)
        let question = atGate ? "核准以上复核意见，整理资料并导出演示包" : "批准本次离线读取、写入及所列工具"
        guard try StudyHost.accept(question, details: review, automatic: automatic) else {
            try await scheduler.decline(ticket)
            throw HostError.declined
        }
        let approval = ControlApproval(read: true, write: true, tools: required, gate: ticket.gate?.id)
        return try await scheduler.start(ticket, approval: approval)
    }

    func verifyReports(_ pending: SavedRun, in library: Library) async throws {
        struct Count: Decodable { let index: Int; let count: Int }
        guard pending.value.state == .awaitingApproval, pending.value.pendingApproval?.id == gate.id,
              pending.value.spend.toolCalls == 1,
              let pin = pending.value.steps.first(where: { $0.kind == .tool })?.output
        else { throw HostError.checkpoint }
        let text = try await library.read(pin).content.text
        let count = try JSONDecoder().decode(Count.self, from: Data(text.utf8))
        guard count.index == 1, count.count == 1 else { throw HostError.toolResult }
        let reports = pending.value.steps.filter { $0.kind == .agent }
        guard reports.count == inputs.count else { throw HostError.citation }
        for (step, source) in zip(reports, inputs) {
            guard let output = step.output else { throw HostError.citation }
            let report = try await library.read(output)
            guard !report.content.fragments.isEmpty, report.content.fields["facts"] == "unverified"
            else { throw HostError.citation }
            for finding in report.content.fragments {
                let cited = try FindingIndex.sources(for: report.ref(finding.id), in: report)
                guard cited == [source] else { throw HostError.citation }
            }
        }
    }
}
