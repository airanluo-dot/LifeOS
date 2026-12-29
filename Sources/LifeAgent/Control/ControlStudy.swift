import Foundation
import LifeCore

extension ControlBundle {
    /// An editable graph. Select audio, page and claim in that order. Internal
    /// ordinals are resolved only at request time and do not survive a rebind.
    public static func study(profile: ModelProfile = .init()) throws -> ControlBundle {
        try profile.validate()
        let environment = AgentEnvironment(allowLoopback: profile.usesNetwork && !profile.isRemote,
                                           allowRemote: profile.isRemote)
        let a = AgentDefinition(name: "期限复核员", role: "根据原文核对时间范围。",
                                task: "用一句中文说明试行的时长。只引用音频，不把主张当作证据。",
                                profile: profile, environment: environment, tools: ["lifeos_search"])
        let b = AgentDefinition(name: "日程复核员", role: "核对日历摘录能支持的安排。",
                                task: "用一句中文说明摘录记载的日程。只引用 PDF，不引用主张。",
                                profile: profile, environment: environment)
        let c = AgentDefinition(name: "报告编辑", role: "逐条对照两位复核员的观察与原始资料，摘录证据。",
                                task: "分别逐字摘录音频与 PDF 的原句。按原始顺序，第一条仅引用音频，第二条仅引用 PDF。不要合并或改写。",
                                profile: profile, environment: environment, verbatimEvidence: true)
        let search = WorkflowNode(name: "检索获批材料", kind: .tool, agentID: a.id,
                                  x: 36, y: 180, tool: "lifeos_search", arguments: #"{"query":""}"#)
        let ready = WorkflowNode(name: "是否提到试行", kind: .condition, parentID: search.id,
                                 x: 326, y: 180, inputIndices: [], test: .contains, operand: "试")
        let first = WorkflowNode(name: "核对试行时长", agentID: a.id, parentID: ready.id,
                                 x: 616, y: 28, inputIndices: [1, 3])
        let second = WorkflowNode(name: "核对日程", agentID: b.id, parentID: ready.id,
                                  x: 616, y: 221, inputIndices: [2, 3])
        let missing = WorkflowNode(name: "未提试行 · 统计材料", kind: .map, parentID: ready.id,
                                   x: 616, y: 414, inputIndices: [], transform: .count)
        let gate = WorkflowNode(name: "核准复核意见", kind: .approval, parentID: ready.id,
                                x: 906, y: 130, inputIndices: [],
                                instruction: "请对照原文核查两位复核员的观察，然后决定是否生成报告。")
        let editor = WorkflowNode(name: "生成引证报告", agentID: c.id, parentID: gate.id, x: 1_196, y: 130)
        let collect = WorkflowNode(name: "整理报告所用资料", kind: .organize, parentID: editor.id,
                                   x: 1_486, y: 130, inputIndices: [])
        let nodes = [search, ready, first, second, missing, gate, editor, collect]
        let edges = [
            WorkflowEdge(from: search.id, to: ready.id, mapping: .references),
            WorkflowEdge(from: ready.id, to: first.id, route: .whenTrue),
            WorkflowEdge(from: ready.id, to: second.id, route: .whenTrue),
            WorkflowEdge(from: ready.id, to: missing.id, route: .whenFalse, mapping: .references),
            WorkflowEdge(from: first.id, to: gate.id, mapping: .findings),
            WorkflowEdge(from: second.id, to: gate.id, mapping: .findings),
            WorkflowEdge(from: gate.id, to: editor.id, mapping: .output),
            WorkflowEdge(from: editor.id, to: collect.id, mapping: .references)
        ]
        let workflow = WorkflowDefinition(name: "试行计划 · 多方复核", nodes: nodes, edges: edges,
                                          budget: ControlBudget(parallelism: 2, timeoutSeconds: 1_800))
        let tools = try ToolRegistry.builtins.filter { $0.id == "lifeos_search" }.map(ControlTool.init)
        let bundle = ControlBundle(agents: [a, b, c], workflows: [workflow], tools: tools)
        try bundle.validate()
        return bundle
    }
}
