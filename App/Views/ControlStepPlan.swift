import LifeAgent
import SwiftUI

/// The same read-only definition accompanies import, export and execution
/// reviews. Plan indices and resolved excerpts are different coordinate spaces.
struct ControlStepPlan: View {
    let node: WorkflowNode
    let graph: WorkflowDefinition
    let agents: [AgentDefinition]
    var assigned: [String]? = nil

    private func name(_ id: UUID) -> String {
        guard let value = graph.nodes.first(where: { $0.id == id }) else { return id.uuidString }
        guard graph.nodes.contains(where: { $0.name == value.name && $0.id != id }) else { return value.name }
        return value.name + " · " + String(id.uuidString.prefix(8))
    }

    private var worker: AgentDefinition? { agents.first { $0.id == node.agentID } }

    private var inputNames: String {
        if let assigned {
            return assigned.isEmpty ? tr("No directly assigned sources") : assigned.joined(separator: ", ")
        }
        guard let chosen = node.inputIndices else { return tr("All Reviewed Items") }
        return chosen.isEmpty ? tr("Mapped Data and Memory Only") : chosen.map(String.init).joined(separator: ", ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(name(node.id), systemImage: node.kind.editorSymbol).font(.headline)
            if let id = node.agentID {
                if let worker {
                    Text(verbatim: worker.name + " · " + worker.profile.model + " · " + String(id.uuidString.prefix(8)))
                } else { Text(verbatim: id.uuidString).font(.caption.monospaced()) }
            }
            if let parent = node.parentID {
                Text(fmt("Child of %@", name(parent))).foregroundStyle(.secondary)
            }
            LabeledContent(tr("Inputs"), value: inputNames)
            settings
            if !node.instruction.isEmpty { Text(verbatim: node.instruction).textSelection(.enabled) }
            if node.requireAllInputs == true {
                Label(tr("Require every incoming branch"), systemImage: "arrow.triangle.merge")
            }
            ForEach(graph.edges.filter { $0.to == node.id }) { edge in
                Label(name(edge.from) + " · " + edge.route.editorTitle + " · " + edge.mapping.editorTitle,
                      systemImage: "arrow.turn.down.right").foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .padding(.vertical, 4)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var settings: some View {
        switch node.kind {
        case .condition, .loop:
            if let entry = node.loopStart, node.kind == .loop {
                LabeledContent(tr("Repeat from"), value: name(entry))
                Text(fmt("Up to %lld passes", node.iterations))
            }
            LabeledContent(tr("Test"), value: node.test.editorTitle)
            if node.test.needsOperand {
                Text(verbatim: node.operand.debugDescription).font(.callout.monospaced()).textSelection(.enabled)
            }
        case .map:
            LabeledContent(tr("Transform"), value: node.transform.editorTitle)
            if node.transform == .jsonField {
                LabeledContent(tr("JSON field name"), value: node.operand.debugDescription)
            }
        case .tool:
            Text(verbatim: node.tool + " " + node.arguments).font(.callout.monospaced()).textSelection(.enabled)
        case .agent:
            if node.offerTools { Label(tr("Allow model tool requests"), systemImage: "wrench.and.screwdriver") }
        case .organize: Text(tr("Keep the original references in order."))
        case .approval: Text(tr("Pause for a decision"))
        }
    }
}
