import LifeAgent
import LifeCore
import SwiftUI

/// A version is saved only through the owning control center. Existing runs keep
/// their original definition. Duplicating starts with a new ID assigned by the caller.
struct AgentEditor: View {
    let initial: AgentDefinition
    let library: Library
    let tools: [ToolDefinition]
    let onSave: @MainActor (AgentDefinition) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft: AgentDraft
    @State private var tab = AgentTab.instructions
    @State private var saving = false
    @State private var error: String?
    @State private var discard = false

    init(initial: AgentDefinition, library: Library, tools: [ToolDefinition],
         onSave: @escaping @MainActor (AgentDefinition) async throws -> Void) {
        self.initial = initial
        self.library = library
        self.tools = tools
        self.onSave = onSave
        _draft = State(initialValue: AgentDraft(initial))
    }

    private var issue: AgentDraft.Issue? { draft.issue(library: library.id, tools: tools) }

    var body: some View {
        VStack(spacing: 0) {
            header.padding(.horizontal, 20).padding(.vertical, 14)
            Divider()
            Form {
                switch tab {
                case .instructions: instructions
                case .model: AgentEditorModel(draft: $draft)
                case .sources: AgentEditorSources(draft: $draft, library: library)
                case .tools: toolSettings
                case .limits: limits
                }
            }
            .formStyle(.grouped)
            Divider()
            actions.padding(.horizontal, 20).padding(.vertical, 12)
        }
        .frame(minWidth: 756, idealWidth: 790, maxWidth: .infinity,
               minHeight: 435, idealHeight: 590, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agent.editor")
        .disabled(saving)
        .interactiveDismissDisabled(saving || draft.value != initial)
        .onChange(of: draft.value) { _, _ in error = nil }
        .confirmationDialog(tr("Discard this agent draft?"), isPresented: $discard, titleVisibility: .visible) {
            Button(tr("Discard Changes"), role: .destructive) { dismiss() }
            Button(tr("Cancel"), role: .cancel) {}
        } message: {
            Text(tr("Changes already made in Keychain will be kept."))
        }
    }

    private var header: some View {
        VStack(spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "person.crop.square").font(.title2).foregroundStyle(.tint).accessibilityHidden(true)
                TextField(tr("Agent name"), text: $draft.value.name)
                    .font(.title3.weight(.semibold)).textFieldStyle(.plain)
                    .accessibilityIdentifier("agent.name")
                Toggle(tr("Enabled"), isOn: $draft.value.enabled).toggleStyle(.switch)
                    .accessibilityIdentifier("agent.enabled")
            }
            Picker(tr("Agent settings"), selection: $tab) {
                ForEach(AgentTab.allCases, id: \.self) { section in
                    Text(section.title).tag(section)
                        .accessibilityIdentifier("agent.tab.\(section.rawValue)")
                }
            }
            .pickerStyle(.segmented).labelsHidden()
            .accessibilityIdentifier("agent.tabs")
        }
    }

    @ViewBuilder
    private var instructions: some View {
        Section {
            instruction(tr("Role"), text: $draft.value.role, id: "agent.role", height: 66)
            instruction(tr("Task"), text: $draft.value.task, id: "agent.task", height: 100)
        } footer: {
            Text(tr("Model requests include both fields. Keep secrets out of instructions."))
        }
        Section {
            LabeledContent(tr("Model"), value: draft.profile.usesNetwork
                           ? draft.profile.model : draft.profile.provider.agentTitle)
            Picker(tr("Output type"), selection: Binding(
                get: { draft.value.format },
                set: { draft.chooseOutput($0) }
            )) {
                ForEach(AgentOutputFormat.allCases, id: \.self) { format in Text(format.controlTitle).tag(format) }
            }
            .disabled(draft.profile.provider == .source)
            .accessibilityIdentifier("agent.outputFormat")
            if draft.value.format == .evidence {
                Toggle(tr("Require one exact quotation per original source"), isOn: Binding(
                    get: { draft.value.verbatimEvidence == true },
                    set: { draft.value.verbatimEvidence = $0 ? true : nil }
                ))
                .disabled(draft.profile.provider == .source)
                .accessibilityIdentifier("agent.verbatim")
            } else {
                if draft.value.format == .json {
                    TextField(tr("JSON text fields"), text: $draft.jsonKeyList, prompt: Text(verbatim: "excerpt,topic"))
                        .font(.body.monospaced())
                        .accessibilityIdentifier("agent.jsonKeys")
                    Text(tr("Enter keys separated by commas to require exactly those text fields. Leave blank for any JSON object."))
                        .font(.callout).foregroundStyle(.secondary)
                }
                Text(tr("Describe the expected output in Task. Generated documents and JSON are unverified."))
                    .font(.callout).foregroundStyle(.secondary)
            }
            LabeledContent(tr("Pinned memory"), value: String(draft.value.memory.count))
            LabeledContent(tr("Selected tools"), value: String(draft.value.tools.count))
        } footer: {
            Text(tr("Saving creates a version. Save the workflow again to use it."))
        }
    }

    private func instruction(_ label: String, text: Binding<String>, id: String, height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.headline)
            TextEditor(text: text)
                .font(.body)
                .frame(minHeight: height)
                .accessibilityLabel(label)
                .accessibilityIdentifier(id)
        }
    }

    @ViewBuilder
    private var toolSettings: some View {
        Section {
            ForEach(tools) { tool in
                let selected = draft.value.tools.contains(tool.id)
                Toggle(isOn: Binding(get: { selected }, set: { on in
                    if on && !selected { draft.value.tools.append(tool.id) }
                    if !on { draft.value.tools.removeAll { $0 == tool.id } }
                })) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(verbatim: tool.controlTitle)
                            Text(verbatim: tool.id).font(.caption.monospaced()).foregroundStyle(.secondary)
                            if !tool.enabled { Text(tr("Disabled")).foregroundStyle(.secondary) }
                        }
                        Text(verbatim: tool.controlSummary).foregroundStyle(.secondary).font(.callout)
                    }
                }
                .disabled(!selected && (!tool.enabled || draft.value.tools.count >= 32))
                .accessibilityIdentifier("agent.tool.\(tool.id)")
            }
            ForEach(draft.value.tools.filter { id in !tools.contains { $0.id == id } }, id: \.self) { id in
                HStack {
                    Label(fmt("Missing tool · %@", id), systemImage: "exclamationmark.triangle")
                    Spacer()
                    Button(tr("Remove")) { draft.value.tools.removeAll { $0 == id } }
                }
            }
            if tools.isEmpty && draft.value.tools.isEmpty {
                Text(tr("No tools are available in this library.")).foregroundStyle(.secondary)
            }
        } header: {
            Text(fmt("Read-only tools · %lld of 32", draft.value.tools.count))
        } footer: {
            Text(tr("Each tool also needs approval for the current run. Tools see only approved sources."))
        }
    }

    @ViewBuilder
    private var limits: some View {
        Section {
            Stepper(fmt("Concurrent tasks · %lld", draft.value.environment.concurrency),
                    value: $draft.value.environment.concurrency, in: 1...8)
                .accessibilityIdentifier("agent.concurrency")
            AgentNumberField(draft: $draft, field: .bytes, title: tr("Input bytes per step"))
            Stepper(fmt("Tool rounds per step · %lld", draft.value.environment.maxToolRounds),
                    value: $draft.value.environment.maxToolRounds, in: 0...8)
                .accessibilityIdentifier("agent.rounds")
        } header: {
            Text(tr("Execution limits"))
        } footer: {
            Text(tr("Zero rounds prevents model tool requests. The workflow also limits total calls, tokens and spending."))
        }
        if draft.profile.provider != .source {
            Section {
                AgentNumberField(draft: $draft, field: .context, title: tr("Context tokens"))
                AgentNumberField(draft: $draft, field: .output, title: tr("Maximum output tokens"))
                AgentNumberField(draft: $draft, field: .timeout, title: tr("Timeout in seconds"))
                LabeledContent(tr("Temperature")) {
                    Slider(value: $draft.value.profile.temperature, in: 0...2, step: 0.05)
                        .accessibilityLabel(tr("Temperature"))
                        .accessibilityIdentifier("agent.temperature")
                    Text(draft.profile.temperature.formatted(.number.precision(.fractionLength(2))))
                        .monospacedDigit().frame(minWidth: 38)
                }
            } header: {
                Text(tr("Generation"))
            } footer: {
                Text(tr("Context includes the request and reserved output. Oversized requests stop before sending."))
            }
        }
        if draft.profile.usesNetwork {
            Section {
                AgentNumberField(draft: $draft, field: .inputPrice, title: tr("Input USD per million tokens"))
                AgentNumberField(draft: $draft, field: .outputPrice, title: tr("Output USD per million tokens"))
            } header: {
                Text(tr("Estimated cost"))
            } footer: {
                Text(tr("Fill both prices to estimate cost. Leave both blank for unknown cost. Enter zero only for free services."))
            }
        }
    }

    private var actions: some View {
        HStack(spacing: 12) {
            if let error {
                InlineIssue(text: error)
            } else if let issue {
                Button { tab = issue.section } label: {
                    Label(issue.message, systemImage: "exclamationmark.circle")
                        .multilineTextAlignment(.leading).font(.callout)
                }
                .buttonStyle(.link)
                .accessibilityIdentifier("agent.issue")
            } else {
                Label(draft.profile.provider.agentTitle, systemImage: draft.profile.isRemote ? "network" : "desktopcomputer")
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if saving { ProgressView().controlSize(.small) }
            Button(tr("Cancel")) {
                if draft.value == initial { dismiss() } else { discard = true }
            }
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier("agent.cancel")
            Button(tr("Save")) { save() }
                .keyboardShortcut(.defaultAction)
                .disabled(issue != nil)
                .accessibilityIdentifier("agent.save")
        }
    }

    private func save() {
        guard !saving, issue == nil else { return }
        saving = true
        error = nil
        let frozen = draft.value
        Task {
            defer { saving = false }
            do {
                try frozen.validate(library: library.id)
                if frozen.enabled && !frozen.pins.isEmpty {
                    _ = try await library.projected(ScopedSelection(frozen.pins, spaces: frozen.environment.spaces))
                }
                try await onSave(frozen)
                dismiss()
            } catch ControlFailure.invalidScope {
                self.error = AgentDraft.Issue.scope.message
            } catch {
                self.error = userMessage(error)
            }
        }
    }
}

private struct AgentNumberField: View {
    @Binding var draft: AgentDraft
    let field: AgentDraft.Field
    let title: String

    var body: some View {
        TextField(title, text: Binding(get: { draft.text(field) }, set: { draft.set($0, for: field) }))
            .monospacedDigit()
            .multilineTextAlignment(.trailing)
            .accessibilityIdentifier("agent.\(field.rawValue)")
    }
}

private enum AgentTab: String, CaseIterable {
    case instructions, model, sources, tools, limits

    var title: String {
        switch self {
        case .instructions: tr("Instructions")
        case .model: tr("Model")
        case .sources: tr("Sources & Memory")
        case .tools: tr("Tools")
        case .limits: tr("Limits")
        }
    }
}

private extension AgentDraft.Issue {
    var section: AgentTab {
        switch self {
        case .name, .role, .task, .jsonKeys, .invalid: .instructions
        case .endpoint, .model, .connection: .model
        case .scope: .sources
        case .tools: .tools
        case .prices, .context, .timeout, .bytes: .limits
        }
    }

    var message: String {
        switch self {
        case .name: tr("Enter a name up to 256 UTF-8 bytes.")
        case .role: tr("Enter a role up to 8,192 UTF-8 bytes.")
        case .task: tr("Enter a task up to 8,192 UTF-8 bytes.")
        case .jsonKeys: tr("Use up to 16 distinct names of 1–64 letters (A–Z, a–z), digits or underscores. Start with a letter or underscore.")
        case .model: tr("Enter a valid model ID.")
        case .endpoint: tr("Check the provider and service URL.")
        case .connection: tr("Review and allow this connection under Model.")
        case .prices: tr("Use two prices between 0 and 1,000,000 or leave both blank.")
        case .context: tr("Use 256–1,048,576 context tokens and a smaller output of 1–65,536.")
        case .timeout: tr("Set a timeout from 1 to 600 seconds.")
        case .scope: tr("Check allowed spaces and pinned sources.")
        case .tools: tr("Remove unavailable tools or disable this agent.")
        case .bytes: tr("Set the input limit from 1 to 131,072 bytes.")
        case .invalid: tr("Check the agent name, instructions and saved references.")
        }
    }
}
