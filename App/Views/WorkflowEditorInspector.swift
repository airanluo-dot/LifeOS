import LifeAgent
import SwiftUI

struct WorkflowNodeInspector: View {
    @Binding var draft: WorkflowDraft
    let node: WorkflowNode
    let agents: [AgentDefinition]
    let tools: [ToolDefinition]
    let addChild: (AgentDefinition) -> Void

    private var binding: Binding<WorkflowNode> {
        Binding(get: { draft.node(node.id) ?? node }, set: { draft.update($0) })
    }

    private var upstream: [WorkflowNode] { draft.ancestors(of: node.id) }
    private var destinations: [WorkflowNode] { draft.destinations(from: node.id) }
    private var connections: [WorkflowEdge] {
        draft.value.edges.filter { $0.from == node.id || $0.to == node.id }
    }

    var body: some View {
        Label(node.kind.editorTitle, systemImage: node.kind.editorSymbol).font(.headline)
        TextField(tr("Step name"), text: binding.name)
            .accessibilityIdentifier("workflow.stepName")
        settings
        Divider()
        WorkflowInputPicker(indices: binding.inputIndices)
        if connections.filter({ $0.to == node.id }).count > 1 {
            Toggle(tr("Require every incoming branch"), isOn: Binding(
                get: { binding.wrappedValue.requireAllInputs == true },
                set: { binding.wrappedValue.requireAllInputs = $0 ? true : nil }
            ))
            .accessibilityIdentifier("workflow.allBranches")
            Text(tr("When this is off, one matching branch is enough. A failed dependency always blocks the step."))
                .workflowHint()
        }
        Divider()
        relationships
        Divider()
        movement
    }

    @ViewBuilder private var settings: some View {
        switch node.kind {
        case .agent, .tool: WorkflowWorkerSettings(node: binding, agents: agents, tools: tools)
        case .condition, .loop:
            if node.kind == .loop {
                Picker(tr("Repeat from"), selection: binding.loopStart) {
                    Text(tr("Choose a step")).tag(UUID?.none)
                    ForEach(upstream.filter { $0.kind != .loop }) { entry in
                        Text(verbatim: draft.displayName(entry)).tag(Optional(entry.id))
                    }
                }.accessibilityIdentifier("workflow.loopStart")
                Stepper(fmt("Up to %lld passes", node.iterations), value: binding.iterations, in: 1...32)
                Text(tr("Repeat while the condition holds. Only the repeat step can lead out of the loop."))
                    .workflowHint()
            }
            Picker(tr("Test"), selection: binding.test) {
                ForEach(ValueTest.allCases, id: \.self) { test in Text(test.editorTitle).tag(test) }
            }.accessibilityIdentifier("workflow.test")
            if node.test.needsOperand {
                TextField(node.test == .countAtLeast ? tr("Minimum inputs") : tr("Text to match"),
                          text: binding.operand)
                    .accessibilityIdentifier("workflow.operand")
            }
            Text(tr("Tests the mapped values and assigned excerpts.")).workflowHint()
        case .map:
            Picker(tr("Transform"), selection: binding.transform) {
                ForEach(ValueTransform.allCases, id: \.self) { value in Text(value.editorTitle).tag(value) }
            }.accessibilityIdentifier("workflow.transform")
            if node.transform == .jsonField {
                TextField(tr("JSON field name"), text: binding.operand)
                    .accessibilityIdentifier("workflow.fieldName")
            }
        case .approval:
            TextField(tr("Question for the reviewer"), text: binding.instruction, axis: .vertical)
                .lineLimit(2...6).accessibilityIdentifier("workflow.question")
            Text(tr("Pause here until a person reviews the current inputs and approves this step.")).workflowHint()
        case .organize:
            Text(tr("Save the assigned sources and mapped references as a selection named after this step."))
                .workflowHint()
        }
    }

    @ViewBuilder private var relationships: some View {
        Text(tr("Step Connections")).font(.headline)
        if !upstream.isEmpty {
            Picker(tr("Parent task"), selection: binding.parentID) {
                Text(tr("Workflow root")).tag(UUID?.none)
                ForEach(upstream) { parent in Text(verbatim: draft.displayName(parent)).tag(Optional(parent.id)) }
            }
            .accessibilityIdentifier("workflow.parent")
        }
        Menu {
            ForEach(destinations) { destination in
                Button {
                    draft.connect(from: node.id, to: destination.id)
                } label: {
                    Label { Text(verbatim: draft.displayName(destination)) } icon: {
                        Image(systemName: destination.kind.editorSymbol)
                    }
                }
                .accessibilityIdentifier("workflow.connect." + destination.kind.rawValue)
            }
        } label: { Label(tr("Connect to Step"), systemImage: "arrow.right.circle") }
        .disabled(destinations.isEmpty)
        .accessibilityIdentifier("workflow.connect")
        if draft.canAdd && draft.canConnect && agents.contains(where: \.enabled) {
            Menu {
                ForEach(agents.filter(\.enabled)) { agent in
                    Button { addChild(agent) } label: { Text(verbatim: agent.name) }
                }
            } label: { Label(tr("Add Child Agent"), systemImage: "person.badge.plus") }
            .accessibilityIdentifier("workflow.addChild")
            Text(tr("Child Agents start with a reference mapping and require their own approval.")).workflowHint()
        }
        ForEach(connections) { edge in
            let incoming = edge.to == node.id
            if let other = draft.node(incoming ? edge.from : edge.to) {
                Button { draft.selection = .edge(edge.id) } label: {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: draft.displayName(other)).lineLimit(1)
                            Text(verbatim: edge.editorLabel).font(.caption).foregroundStyle(.secondary)
                        }
                    } icon: { Image(systemName: incoming ? "arrow.left" : "arrow.right") }
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(fmt(incoming ? "From %@" : "To %@", draft.displayName(other)))
                .accessibilityValue(edge.editorLabel)
            }
        }
    }

    private var movement: some View {
        HStack(spacing: 6) {
            Text(tr("Position")).font(.callout)
            Spacer()
            nudge(-12, 0, tr("Move left"), "arrow.left")
            nudge(12, 0, tr("Move right"), "arrow.right")
            nudge(0, -12, tr("Move up"), "arrow.up")
            nudge(0, 12, tr("Move down"), "arrow.down")
        }.controlSize(.small)
    }

    private func nudge(_ dx: Double, _ dy: Double, _ name: String, _ symbol: String) -> some View {
        let delta = CGSize(width: dx, height: dy)
        return Button {
            draft.move(node.id, by: delta)
        } label: { Label(name, systemImage: symbol) }
        .labelStyle(.iconOnly).help(name)
        .disabled(WorkflowDraft.rect(node) == WorkflowDraft.rect(node, offset: delta))
    }
}

private struct WorkflowWorkerSettings: View {
    @Binding var node: WorkflowNode
    let agents: [AgentDefinition]
    let tools: [ToolDefinition]
    private var worker: AgentDefinition? { agents.first { $0.id == node.agentID } }
    private var available: [ToolDefinition] {
        tools.filter { worker?.tools.contains($0.id) == true && $0.enabled }
    }

    var body: some View {
        Picker(tr("Agent"), selection: Binding(get: { node.agentID }, set: { choice in
            guard node.agentID != choice else { return }
            var next = node
            next.agentID = choice
            next.offerTools = false
            next.tool = ""
            next.arguments = "{}"
            node = next
        })) {
            if worker == nil { Text(tr("Choose an Agent")).tag(node.agentID) }
            ForEach(agents) { agent in
                Text(verbatim: agent.name).tag(Optional(agent.id)).disabled(!agent.enabled)
            }
        }.accessibilityIdentifier("workflow.agent")
        if let worker {
            Text(verbatim: worker.profile.model).font(.callout.weight(.medium)).textSelection(.enabled)
            Text(verbatim: worker.task).lineLimit(4).workflowHint()
            if !worker.enabled {
                Label(tr("This Agent is disabled."), systemImage: "pause.circle").font(.callout)
            }
            if node.kind == .agent {
                LabeledContent(tr("Output type"), value: worker.format.controlTitle).font(.callout)
                if let keys = worker.jsonKeys, !keys.isEmpty {
                    LabeledContent(tr("JSON text fields"), value: keys.joined(separator: ", ")).font(.callout)
                }
                if worker.profile.provider == .source {
                    Text(tr("Compare source text · No language model")).workflowHint()
                } else {
                    TextField(tr("Additional instructions"), text: $node.instruction, axis: .vertical)
                        .lineLimit(2...6).accessibilityIdentifier("workflow.instruction")
                }
                Toggle(tr("Allow model tool requests"), isOn: $node.offerTools)
                    .disabled(!node.offerTools && !worker.canOfferTools(tools))
                if node.offerTools {
                    Text(verbatim: worker.tools.joined(separator: ", ")).workflowHint()
                }
                if worker.tools.count > available.count {
                    Label(tr("Some tools are unavailable. Enable them or remove them from this Agent."),
                          systemImage: "exclamationmark.triangle").workflowHint()
                }
            } else {
                toolSettings
            }
        }
    }

    @ViewBuilder private var toolSettings: some View {
        let current = available.first { $0.id == node.tool }
        Picker(tr("Tool"), selection: Binding(get: { node.tool }, set: { choice in
            guard node.tool != choice, let tool = available.first(where: { $0.id == choice }) else { return }
            var next = node
            next.tool = choice
            next.arguments = tool.editorArguments
            node = next
        })) {
            if current == nil { Text(tr("Choose a tool")).tag(node.tool) }
            ForEach(available) { tool in Text(verbatim: tool.id).tag(tool.id) }
        }.disabled(available.isEmpty).accessibilityIdentifier("workflow.tool")
        if let current {
            TextField(tr("JSON arguments"), text: $node.arguments, axis: .vertical)
                .lineLimit(2...8).font(.body.monospaced())
                .accessibilityIdentifier("workflow.arguments")
            if let issue = node.editorIssue(agents: agents, tools: tools) {
                Label(issue, systemImage: "exclamationmark.triangle").workflowHint()
            }
            DisclosureGroup(tr("Input Schema")) {
                Text(verbatim: String(decoding: current.inputSchema, as: UTF8.self))
                    .font(.caption.monospaced()).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else if available.isEmpty {
            Text(tr("This Agent has no enabled tools. Review its tool permissions first.")).workflowHint()
        }
    }
}

private struct WorkflowInputPicker: View {
    @Binding var indices: [Int]?
    private enum Mode: Hashable { case all, numbered, mapped }
    private var mode: Binding<Mode> {
        Binding(get: {
            guard let indices else { return .all }
            return indices.isEmpty ? .mapped : .numbered
        }, set: { choice in
            switch choice {
            case .all: indices = nil
            case .mapped: indices = []
            case .numbered: if indices?.isEmpty != false { indices = [1] }
            }
        })
    }

    var body: some View {
        Picker(tr("Run inputs"), selection: mode) {
            Text(tr("All Reviewed Items")).tag(Mode.all)
            Text(tr("By Number")).tag(Mode.numbered)
            Text(tr("Mapped Data and Memory Only")).tag(Mode.mapped)
        }
        .accessibilityIdentifier("workflow.inputs")
        if let items = indices, !items.isEmpty {
            Text(tr("Numbers follow the frozen selection order at approval.")).workflowHint()
            ForEach(items.indices, id: \.self) { index in
                let number = items[index]
                HStack {
                    Picker(fmt("Source %lld", index + 1), selection: Binding(
                        get: { number }, set: { next in
                            guard indices == items, !items.contains(next) else { return }
                            indices?[index] = next
                        }
                    )) {
                        ForEach(1...64, id: \.self) { value in
                            Text(verbatim: "#\(value)").tag(value).disabled(value != number && items.contains(value))
                        }
                    }
                    if items.count > 1 {
                        WorkflowInputOrder(index: index, count: items.count) { offset in
                            guard items == indices, items.indices.contains(index + offset) else { return }
                            var reordered = items
                            reordered.swapAt(index, index + offset)
                            indices = reordered
                        }
                    }
                    Button { indices?.removeAll { $0 == number } } label: {
                        Label(tr("Remove input number"), systemImage: "minus.circle")
                    }
                    .labelStyle(.iconOnly)
                }
            }
            if let next = (1...64).first(where: { !items.contains($0) }) {
                Button(tr("Add Input Number")) { indices?.append(next) }
            }
        }
    }
}

private struct WorkflowInputOrder: View {
    let index: Int
    let count: Int
    let move: (Int) -> Void

    var body: some View {
        HStack(spacing: 3) {
            Button { move(-1) } label: { Label(tr("Move up"), systemImage: "chevron.up") }
                .help(tr("Move up")).disabled(index == 0)
            Button { move(1) } label: { Label(tr("Move down"), systemImage: "chevron.down") }
                .help(tr("Move down")).disabled(index + 1 == count)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(fmt("Input %lld of %lld", index + 1, count))
        .labelStyle(.iconOnly).controlSize(.small)
    }
}

struct WorkflowEdgeInspector: View {
    @Binding var draft: WorkflowDraft
    let edge: WorkflowEdge
    let agents: [AgentDefinition]

    private var binding: Binding<WorkflowEdge> {
        Binding(get: { draft.value.edges.first { $0.id == edge.id } ?? edge },
                set: { draft.update($0) })
    }

    var body: some View {
        if let start = draft.node(edge.from), let end = draft.node(edge.to) {
            let incoming = draft.value.edges.filter { $0.to == edge.to }
            Label(tr("Connection"), systemImage: "arrow.right.circle").font(.headline)
            Button(fmt("From %@", draft.displayName(start))) { draft.selection = .node(start.id) }
                .accessibilityIdentifier("workflow.from")
            Button(fmt("To %@", draft.displayName(end))) { draft.selection = .node(end.id) }
                .accessibilityIdentifier("workflow.to")
            if incoming.count > 1, let index = incoming.firstIndex(where: { $0.id == edge.id }) {
                HStack {
                    Text(fmt("Input %lld of %lld", index + 1, incoming.count))
                    Spacer()
                    WorkflowInputOrder(index: index, count: incoming.count) { offset in
                        draft.moveInput(edge, by: offset)
                    }
                }
            }
            Divider()
            if start.kind == .condition {
                Picker(tr("Branch"), selection: binding.route) {
                    ForEach(EdgeRoute.allCases, id: \.self) { route in Text(route.editorTitle).tag(route) }
                }.accessibilityIdentifier("workflow.route")
            }
            Picker(tr("Pass to next step"), selection: binding.mapping) {
                ForEach(DataMapping.allCases, id: \.self) { mapping in
                    Text(mapping.editorTitle).tag(mapping)
                        .disabled(!mapping.canDeliver(to: end.kind) || !mapping.canRead(from: start, agents: agents))
                        .accessibilityIdentifier("workflow.mapping." + mapping.rawValue)
                }
            }
            .accessibilityIdentifier("workflow.mapping")
            if let issue = edge.mappingIssue(from: start, to: end, agents: agents) {
                Label(issue, systemImage: "exclamationmark.triangle").workflowHint()
            } else if edge.mapping == .orderOnly {
                Text(tr("Wait for the previous step without passing its data.")).workflowHint()
            } else if edge.mapping == .count {
                Text(tr("Pass the source count without forwarding the excerpts.")).workflowHint()
            } else if end.kind == .agent && edge.mapping != .references {
                Text(tr("Only mapped text is passed. For citations, assign sources or use References.")).workflowHint()
            } else {
                Text(tr("The receiving step still needs permission for every source it uses.")).workflowHint()
            }
        }
    }
}

struct WorkflowBudgetInspector: View {
    @Binding var budget: ControlBudget

    var body: some View {
        Label(tr("Workflow Limits"), systemImage: "slider.horizontal.3").font(.headline)
        Text(tr("All branches, repeated steps and retries share these limits.")).workflowHint()
        Stepper(fmt("%lld at once", budget.parallelism), value: $budget.parallelism, in: 1...8)
        limit(tr("Input bytes"), $budget.maxBytes, range: 1...67_108_864)
        limit(tr("Tokens"), $budget.maxTokens, range: 0...16_777_216)
        limit(tr("Tool calls"), $budget.maxToolCalls, range: 0...512)
        limit(tr("Model calls"), $budget.maxModelCalls, range: 0...256)
        limit(tr("Timeout (seconds)"), $budget.timeoutSeconds, range: 1...86_400)
        Divider()
        Toggle(tr("Set a cost limit"), isOn: Binding(
            get: { budget.maxCostUSD != nil }, set: { budget.maxCostUSD = $0 ? 0 : nil }
        ))
        if budget.maxCostUSD != nil {
            HStack {
                Text(tr("Limit (USD)"))
                TextField(tr("Limit (USD)"), value: Binding(
                    get: { budget.maxCostUSD ?? 0 }, set: { budget.maxCostUSD = $0 }
                ), format: .number.precision(.fractionLength(0...8)))
                .multilineTextAlignment(.trailing)
            }
            Text(tr("Unknown remote prices block execution when a cost limit is set.")).workflowHint()
        }
        Text(tr("Saving binds the current Agent versions. Running requires a separate approval.")).workflowHint()
    }

    private func limit(_ title: String, _ value: Binding<Int>, range: ClosedRange<Int>) -> some View {
        HStack {
            Text(title).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            TextField(title, value: value, format: .number.grouping(.never))
                .multilineTextAlignment(.trailing).frame(width: 96)
        }
        .help(fmt("Allowed range %lld–%lld", range.lowerBound, range.upperBound))
    }
}

private extension View {
    func workflowHint() -> some View {
        font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}
