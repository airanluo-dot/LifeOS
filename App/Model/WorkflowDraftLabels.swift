import Foundation
import LifeAgent

extension NodeKind {
    var needsWorker: Bool { self == .agent || self == .tool }

    var editorTitle: String {
        switch self {
        case .agent: tr("Agent")
        case .tool: tr("Run Tool")
        case .condition: tr("Condition")
        case .map: tr("Map Values")
        case .loop: tr("Repeat")
        case .approval: tr("Human Approval")
        case .organize: tr("Save Selection")
        }
    }

    var editorSymbol: String {
        switch self {
        case .agent: "cpu"
        case .tool: "wrench.and.screwdriver"
        case .condition: "arrow.triangle.branch"
        case .map: "arrow.left.arrow.right"
        case .loop: "arrow.triangle.2.circlepath"
        case .approval: "hand.raised"
        case .organize: "rectangle.stack"
        }
    }
}

extension EdgeRoute {
    var editorTitle: String {
        switch self {
        case .always: tr("Always")
        case .whenTrue: tr("If True")
        case .whenFalse: tr("If False")
        }
    }
}

extension DataMapping {
    func canRead(from node: WorkflowNode, agents: [AgentDefinition]) -> Bool {
        guard self == .findings else { return true }
        return node.kind == .agent && agents.first { $0.id == node.agentID }?.format == .evidence
    }

    var editorTitle: String {
        switch self {
        case .orderOnly: tr("Order Only")
        case .references: tr("References")
        case .output: tr("Output Text")
        case .findings: tr("Findings")
        case .count: tr("Count")
        }
    }
}

extension ValueTransform {
    var editorTitle: String {
        switch self {
        case .join: tr("Join with Line Breaks")
        case .firstLine: tr("First Line")
        case .uniqueLines: tr("Unique Lines")
        case .count: tr("Count")
        case .jsonField: tr("JSON Field")
        }
    }
}

extension ValueTest {
    var editorTitle: String {
        switch self {
        case .nonempty: tr("Has Text")
        case .contains: tr("Contains")
        case .equals: tr("Equals")
        case .countAtLeast: tr("At Least This Many Inputs")
        case .always: tr("Always")
        }
    }

    var needsOperand: Bool { self == .contains || self == .equals || self == .countAtLeast }
}

extension AgentDefinition {
    /// The execution preview requires the entire proposed catalog. Silently
    /// offering a subset would make a graph that cannot receive a ticket.
    func canOfferTools(_ installed: [ToolDefinition]) -> Bool {
        guard !tools.isEmpty, profile.provider != .source, environment.maxToolRounds > 0 else { return false }
        let enabled = Set(installed.filter(\.enabled).map(\.id))
        return Set(tools).isSubset(of: enabled)
    }
}

extension WorkflowNode {
    func editorSummary(_ agents: [AgentDefinition]) -> String {
        switch kind {
        case .agent:
            guard let worker = agents.first(where: { $0.id == agentID }) else { return tr("Choose an Agent") }
            return worker.name + " · " + worker.profile.model
        case .tool: return !tool.isEmpty ? tool : tr("Choose a tool")
        case .condition: return test.editorTitle + (test.needsOperand ? " · " + operand : "")
        case .map: return transform.editorTitle
        case .loop: return fmt("Up to %lld passes", iterations)
        case .approval: return instruction.isEmpty ? tr("Pause for a decision") : instruction
        case .organize: return tr("Keep the original references in order.")
        }
    }

    /// Friendly diagnostics before the authoritative WorkflowDefinition and
    /// ControlStore checks. No invocation or grant occurs in the editor.
    func editorIssue(agents: [AgentDefinition], tools: [ToolDefinition]) -> String? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.utf8.count > 256 {
            return tr("Enter a step name of up to 256 UTF-8 bytes.")
        }
        if kind.needsWorker {
            guard let worker = agents.first(where: { $0.id == agentID }) else { return tr("Choose an Agent") }
            let available = tools.filter { worker.tools.contains($0.id) && $0.enabled }
            if kind == .tool {
                guard let selected = available.first(where: { $0.id == tool }) else {
                    return tr("Choose an enabled tool allowed for this Agent.")
                }
                do { try selected.validateArguments(Data(arguments.utf8)) }
                catch { return tr("Check the JSON arguments against this tool’s input schema.") }
            }
            if offerTools && !worker.canOfferTools(tools) {
                return tr("This Agent cannot request tools. Change the Agent or turn off tool requests.")
            }
        }
        if kind == .loop && loopStart == nil { return tr("Choose an earlier step as the loop entry.") }
        if kind == .condition || kind == .loop {
            if test == .countAtLeast && !(0...65_536).contains(Int(operand) ?? -1) {
                return tr("Enter a count from 0 to 65,536.")
            }
            if test == .contains && operand.isEmpty { return tr("Enter the text to match.") }
        }
        if kind == .map && transform == .jsonField && operand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return tr("Enter the JSON field name.")
        }
        return nil
    }
}

extension WorkflowEdge {
    var editorLabel: String {
        route == .always ? mapping.editorTitle : route.editorTitle + " · " + mapping.editorTitle
    }

    func mappingIssue(from source: WorkflowNode, to target: WorkflowNode? = nil, agents: [AgentDefinition]) -> String? {
        if let target, !mapping.canDeliver(to: target.kind) {
            return tr("Tool and selection steps accept References or Order Only.")
        }
        if mapping == .output, source.kind == .agent, let target, target.kind == .map, target.transform == .jsonField,
           let keys = agents.first(where: { $0.id == source.agentID })?.jsonKeys, !keys.isEmpty,
           !keys.contains(target.operand) {
            return tr("Select a JSON field declared by the upstream Agent.")
        }
        guard !mapping.canRead(from: source, agents: agents) else { return nil }
        return tr("Findings require an evidence review. Select Output Text for Markdown or JSON.")
    }
}

extension ToolDefinition {
    var editorArguments: String {
        switch operationName {
        case "search": #"{"query":""}"#
        case "matchingLines", "countOccurrences": #"{"index":1,"query":""}"#
        default: #"{"index":1}"#
        }
    }
}
