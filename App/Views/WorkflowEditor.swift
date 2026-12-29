import SwiftUI
import LifeAgent

/// A single window's mutable copy. Saving returns the same value the scheduler
/// validates. Opening an editor or drawing a connection grants no permissions.
struct WorkflowEditor: View {
    let initial: WorkflowDefinition
    let agents: [AgentDefinition]
    let tools: [ToolDefinition]
    let onSave: @MainActor (WorkflowDefinition) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var draft: WorkflowDraft
    @State private var listMode = false
    @State private var showInspector = true
    @State private var saving = false
    @State private var issue: String?
    @State private var confirmDiscard = false
    @State private var confirmRemove = false

    init(initial: WorkflowDefinition, agents: [AgentDefinition], tools: [ToolDefinition],
         onSave: @escaping @MainActor (WorkflowDefinition) async throws -> Void) {
        self.initial = initial
        self.agents = agents
        self.tools = tools
        self.onSave = onSave
        _draft = State(initialValue: WorkflowDraft(initial))
    }

    var body: some View {
        VStack(spacing: 0) {
            header.padding(.horizontal, 18).padding(.vertical, 13)
            Divider()
            GeometryReader { frame in
                HStack(spacing: 0) {
                    workspace.frame(maxWidth: .infinity, maxHeight: .infinity)
                    if showInspector {
                        Divider()
                        inspector.frame(width: min(342, max(268, frame.size.width * 0.34)))
                    }
                }
            }
            Divider()
            footer.padding(.horizontal, 18).padding(.vertical, 12)
        }
        .frame(minWidth: 816, idealWidth: 960, maxWidth: .infinity,
               minHeight: 430, idealHeight: 604, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workflow.editor")
        .disabled(saving)
        .interactiveDismissDisabled(saving || draft.value != initial)
        .onChange(of: draft.value) { _, _ in issue = nil }
        .onChange(of: issue) { _, message in if message != nil { showInspector = true } }
        .confirmationDialog(tr("Discard the changes to this workflow?"), isPresented: $confirmDiscard,
                            titleVisibility: .visible) {
            Button(tr("Discard Changes"), role: .destructive) { dismiss() }
            Button(tr("Cancel"), role: .cancel) {}
        }
        .confirmationDialog(tr("Remove the selected step or connection?"), isPresented: $confirmRemove,
                            titleVisibility: .visible) {
            Button(tr("Remove from Workflow"), role: .destructive) { draft.removeSelection() }
            Button(tr("Cancel"), role: .cancel) {}
        } message: {
            Text(tr("Related connections and disconnected parent or loop assignments are removed too. You can undo this edit."))
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .font(.title2).foregroundStyle(.tint).accessibilityHidden(true)
            TextField(tr("Workflow name"), text: Binding(
                get: { draft.value.name }, set: { draft.rename($0) }
            ))
            .font(.title3.weight(.semibold)).textFieldStyle(.plain)
            .accessibilityIdentifier("workflow.name")
            .frame(minWidth: 80, maxWidth: .infinity)
            Picker(tr("Workflow view"), selection: $listMode) {
                Text(tr("Canvas")).tag(false)
                Text(tr("List")).tag(true)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .accessibilityIdentifier("workflow.mode")
            HStack(spacing: 3) {
                Button { draft.undo() } label: { Label(tr("Undo Workflow Edit"), systemImage: "arrow.uturn.backward") }
                    .help(tr("Undo Workflow Edit")).disabled(!draft.canUndo)
                    .keyboardShortcut("z", modifiers: [.command, .control])
                    .accessibilityIdentifier("workflow.undo")
                Button { draft.redo() } label: { Label(tr("Redo Workflow Edit"), systemImage: "arrow.uturn.forward") }
                    .help(tr("Redo Workflow Edit")).disabled(!draft.canRedo)
                    .keyboardShortcut("z", modifiers: [.command, .control, .shift])
                    .accessibilityIdentifier("workflow.redo")
                Button { draft.arrange() } label: { Label(tr("Arrange by Dependency"), systemImage: "rectangle.3.group") }
                    .help(tr("Arrange by Dependency")).disabled(draft.value.nodes.isEmpty)
                    .accessibilityIdentifier("workflow.arrange")
                Button { showInspector = true; draft.selection = .budget } label: {
                    Label(tr("Workflow Limits"), systemImage: "slider.horizontal.3")
                }
                .help(tr("Workflow Limits")).accessibilityIdentifier("workflow.limits")
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless)
            Menu {
                ForEach(NodeKind.allCases, id: \.self) { kind in
                    Button { add(kind) } label: { Label(kind.editorTitle, systemImage: kind.editorSymbol) }
                        .disabled(kind.needsWorker && !agents.contains(where: \.enabled))
                        .accessibilityIdentifier("workflow.add." + kind.rawValue)
                }
                if !agents.contains(where: \.enabled) {
                    Divider()
                    Text(tr("Create or enable an Agent for model and tool steps."))
                }
            } label: { Label(tr("Add Step"), systemImage: "plus") }
            .fixedSize().disabled(!draft.canAdd)
            .accessibilityIdentifier("workflow.add")
            Button { showInspector.toggle() } label: {
                Label(showInspector ? tr("Hide Workflow Inspector") : tr("Show Workflow Inspector"),
                      systemImage: "sidebar.trailing")
            }
            .buttonStyle(.borderless).labelStyle(.iconOnly)
            .help(showInspector ? tr("Hide Workflow Inspector") : tr("Show Workflow Inspector"))
            .accessibilityIdentifier("workflow.inspectorToggle")
        }
    }

    @ViewBuilder private var workspace: some View {
        if draft.value.nodes.isEmpty {
            ContentUnavailableView {
                Label(tr("Create a workflow"), systemImage: "point.3.connected.trianglepath.dotted")
            } description: {
                Text(tr("Add steps, then drag from an output port to the next step. You can also connect steps in the list."))
            } actions: {
                Button(tr("Start with Approval")) { add(.approval) }
                    .accessibilityIdentifier("workflow.firstApproval")
            }
        } else if listMode {
            WorkflowStepList(draft: $draft, agents: agents)
        } else {
            WorkflowEditorCanvas(draft: $draft, agents: agents)
        }
    }

    private var inspector: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let node = draft.selectedNode {
                    WorkflowNodeInspector(draft: $draft, node: node, agents: agents, tools: tools) { agent in
                        add(.agent, under: node, agent: agent)
                    }
                } else if let edge = draft.selectedEdge {
                    WorkflowEdgeInspector(draft: $draft, edge: edge, agents: agents)
                } else {
                    WorkflowBudgetInspector(budget: Binding(
                        get: { draft.value.budget }, set: { draft.update($0) }
                    ))
                }
                if draft.selectedNode != nil || draft.selectedEdge != nil {
                    Divider()
                    Button(role: .destructive) { confirmRemove = true } label: {
                        Label(tr("Remove from Workflow"), systemImage: "trash")
                    }
                    .accessibilityIdentifier("workflow.remove")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(16)
        }
        .id(draft.selection)
        .background(.background)
        .accessibilityIdentifier("workflow.inspector")
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if saving {
                ProgressView().controlSize(.small)
            } else if let issue {
                Label(issue, systemImage: "exclamationmark.triangle")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("workflow.issue")
            } else {
                Text(fmt("%lld steps · %lld connections · %lld at once",
                         draft.value.nodes.count, draft.value.edges.count, draft.value.budget.parallelism))
                    .font(.callout).foregroundStyle(.secondary)
                    .accessibilityIdentifier("workflow.summary")
            }
            Spacer()
            Button(tr("Cancel")) {
                if draft.value == initial { dismiss() } else { confirmDiscard = true }
            }.keyboardShortcut(.cancelAction).accessibilityIdentifier("workflow.cancel")
            Button(tr("Save Workflow")) { save() }
                .buttonStyle(.borderedProminent)
                .disabled(draft.value.nodes.isEmpty)
                .keyboardShortcut("s", modifiers: [.command])
                .accessibilityIdentifier("workflow.save")
        }
    }

    private func add(_ kind: NodeKind, under parent: WorkflowNode? = nil, agent: AgentDefinition? = nil) {
        showInspector = true
        let worker = kind.needsWorker ? (agent ?? agents.first(where: \.enabled)) : nil
        var suffix = draft.value.nodes.filter { $0.kind == kind }.count + 1
        var title = fmt("%@ %lld", kind.editorTitle, suffix)
        while draft.value.nodes.contains(where: { $0.name == title }) {
            suffix += 1
            title = fmt("%@ %lld", kind.editorTitle, suffix)
        }
        let node = WorkflowNode(name: title, kind: kind, agentID: worker?.id)
        draft.add(node, after: parent?.id, child: parent != nil,
                  mapping: parent == nil ? .orderOnly : .references)
    }

    private func save() {
        guard !saving else { return }
        let definition = draft.value
        if definition.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issue = tr("Give this workflow a name.")
            return
        }
        do { try definition.budget.validate() }
        catch { draft.selection = .budget; issue = tr("Check the workflow limits and try again."); return }
        for node in definition.nodes {
            if definition.lacksSource(for: node, worker: agents.first { $0.id == node.agentID }) {
                draft.selection = .node(node.id)
                issue = tr("Assign sources or connect a References input to this step.")
                return
            }
            if let problem = node.editorIssue(agents: agents, tools: tools) {
                draft.selection = .node(node.id)
                issue = problem
                return
            }
        }
        for edge in definition.edges {
            if let source = draft.node(edge.from), let problem = edge.mappingIssue(from: source, to: draft.node(edge.to), agents: agents) {
                draft.selection = .edge(edge.id)
                issue = problem
                return
            }
        }
        do { try definition.validate() }
        catch ControlFailure.invalidLoop {
            issue = tr("Choose one entry and one exit per loop. Loops cannot overlap or exceed 512 steps in total.")
            return
        } catch {
            issue = tr("Check step names, input numbers, tool arguments, connections and parent assignments.")
            return
        }
        saving = true
        Task { @MainActor in
            do { try await onSave(definition); dismiss() }
            catch { issue = userMessage(error); saving = false }
        }
    }
}

/// Native List selection is the keyboard and VoiceOver equivalent of the graph.
/// The same inspector edits either representation.
private struct WorkflowStepList: View {
    @Binding var draft: WorkflowDraft
    let agents: [AgentDefinition]

    var body: some View {
        List(selection: $draft.selection) {
            Section(tr("Workflow Steps")) {
                ForEach(draft.value.nodes) { node in
                    Label {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: draft.displayName(node)).lineLimit(2)
                            Text(verbatim: node.editorSummary(agents)).font(.caption).foregroundStyle(.secondary)
                            if let id = node.parentID, let parent = draft.node(id) {
                                Text(fmt("Child of %@", draft.displayName(parent))).font(.caption)
                            }
                            if let id = node.loopStart, let entry = draft.node(id) {
                                Text(fmt("Repeat from %@", draft.displayName(entry))).font(.caption)
                            }
                        }
                    } icon: { Image(systemName: node.kind.editorSymbol) }
                    .tag(WorkflowDraft.Selection.node(node.id))
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("workflow.step." + node.kind.rawValue)
                }
            }
            Section(tr("Step Connections")) {
                ForEach(draft.value.edges) { edge in
                    if let start = draft.node(edge.from), let end = draft.node(edge.to) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(fmt("%@ → %@", draft.displayName(start), draft.displayName(end)))
                            Text(verbatim: edge.editorLabel).font(.caption).foregroundStyle(.secondary)
                        }
                        .tag(WorkflowDraft.Selection.edge(edge.id))
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("workflow.edge")
                    }
                }
            }
        }.accessibilityIdentifier("workflow.list")
    }
}
