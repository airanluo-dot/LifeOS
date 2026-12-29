import LifeAgent
import LifeCore
import SwiftUI

struct ControlHeading: View {
    let title: String
    let symbol: String
    let caption: String

    var body: some View {
        HStack(alignment: .center, spacing: 13) {
            Image(systemName: symbol).font(.title).foregroundStyle(.tint)
                .frame(width: 32).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: title).font(.title2.weight(.semibold)).textSelection(.enabled)
                Text(verbatim: caption).font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }
}

struct ControlBlock<Content: View>: View {
    let title: String
    let icon: String
    let content: Content

    init(title: String, icon: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.icon = icon
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: icon).font(.headline)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ControlReference: View {
    let ref: Reference
    let nav: ControlNavigator
    @State private var text: String?
    @State private var unavailable: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            if let unavailable {
                InlineIssue(text: unavailable)
            } else {
                Button { nav.open(ref) } label: {
                    HStack(alignment: .firstTextBaseline) {
                        Image(systemName: ref.fragment == nil ? "doc.text" : "text.quote")
                        Text(verbatim: text ?? ref.url.absoluteString)
                            .lineLimit(2).multilineTextAlignment(.leading)
                    }
                }
                .buttonStyle(.link)
                .accessibilityIdentifier("control.pin." + ref.object.uuidString)
                .help(ref.url.absoluteString)
            }
            Spacer(minLength: 4)
            if let version = ref.revision {
                Text(verbatim: String(version.uuidString.prefix(8))).font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            Menu {
                Button(tr("Open Exact Version")) { nav.open(ref) }
                Button(tr("Add to Selection")) { nav.workspace.collect([ref]) }
                    .disabled(nav.workspace.selection.contains(ref))
                Divider()
                Button(tr("World Tree")) {
                    Task { await nav.workspace.locate(ref, in: .worldTree) }
                }.disabled(ref.fragment != nil)
                Button(tr("Super Timeline")) {
                    Task { await nav.workspace.locate(ref, in: .superTimeline) }
                }.disabled(ref.fragment != nil)
            } label: { Label(tr("More"), systemImage: "ellipsis.circle") }
            .menuStyle(.borderlessButton).labelStyle(.iconOnly).fixedSize()
        }
        .task(id: ref) {
            do {
                let record = try await nav.host.library.read(ref)
                try Task.checkCancellation()
                let part = record.fragment(ref).map { " · " + String($0.quote.prefix(90)) } ?? ""
                text = record.content.title + part
            } catch is CancellationError {}
            catch { unavailable = controlMessage(error) }
        }
    }
}

struct ControlBudgetView: View {
    let budget: ControlBudget
    var spend: ControlSpend?

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 7) {
            GridRow {
                Text(tr("Limit")).foregroundStyle(.secondary)
                if spend != nil { Text(tr("Used or reserved")).foregroundStyle(.secondary) }
                Text(tr("Maximum")).foregroundStyle(.secondary)
            }
            row(tr("Input bytes"), spend?.bytes, budget.maxBytes)
            row(tr("Tokens"), spend?.tokens, budget.maxTokens)
            row(tr("Model calls"), spend?.modelCalls, budget.maxModelCalls)
            row(tr("Tool calls"), spend?.toolCalls, budget.maxToolCalls)
            GridRow {
                Text(tr("Estimated cost"))
                if let spend {
                    Text(verbatim: spend.unknownCost ? tr("Unknown") : controlMoney(spend.costUSD))
                }
                Text(verbatim: budget.maxCostUSD.map { controlMoney($0) } ?? tr("No cost cap"))
            }
        }
        .monospacedDigit().font(.callout)
        Text(fmt("Up to %lld concurrent steps · %lld seconds per approval", budget.parallelism, budget.timeoutSeconds))
            .font(.caption).foregroundStyle(.secondary)
    }

    private func row(_ title: String, _ used: Int?, _ maximum: Int) -> some View {
        GridRow {
            Text(verbatim: title)
            if let used { Text(used, format: .number) }
            Text(maximum, format: .number)
        }
    }
}

struct ControlAgentSummary: View {
    let agent: AgentDefinition

    var body: some View {
        let profile = agent.profile
        let limits = agent.environment
        LabeledContent(tr("Model"), value: profile.provider.agentTitle + " · " + profile.model)
        if profile.usesNetwork {
            LabeledContent(tr("Service"), value: profile.endpoint)
            LabeledContent(tr("Input / output per million tokens"),
                           value: controlMoney(profile.inputUSDPerMillion) + " / " + controlMoney(profile.outputUSDPerMillion))
        }
        if profile.provider == .source {
            Text(tr("Source comparison checks wording and citations. It does not generate language model findings."))
                .font(.callout).foregroundStyle(.secondary)
        }
        if profile.provider != .source && agent.verbatimEvidence == true {
            Label(tr("Require one exact quotation per original source"), systemImage: "text.quote")
        }
        LabeledContent(tr("Spaces"), value: limits.spaces.map(\.title).joined(separator: " · "))
        LabeledContent(tr("Input limit"), value: fmt("%lld bytes", limits.maxInputBytes))
        LabeledContent(tr("Concurrent steps"), value: limits.concurrency.formatted())
        LabeledContent(tr("Tool rounds"), value: limits.maxToolRounds.formatted())
        if !agent.tools.isEmpty {
            LabeledContent(tr("Tools"), value: agent.tools.joined(separator: ", "))
        }
        Text(tr("Role")).font(.subheadline.bold())
        Text(verbatim: agent.role).textSelection(.enabled)
        Text(tr("Task")).font(.subheadline.bold())
        Text(verbatim: agent.task).textSelection(.enabled)
    }
}

struct ControlAgentDetail: View {
    let nav: ControlNavigator
    let item: SavedAgent

    var body: some View {
        let agent = item.value
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ControlHeading(title: agent.name, symbol: "person.crop.circle",
                               caption: agent.enabled ? agent.profile.provider.agentTitle : tr("Disabled"))
                ViewThatFits(in: .horizontal) {
                    HStack { actions }
                    VStack(alignment: .leading) { actions }
                }
                Divider()
                ControlBlock(title: tr("Configuration"), icon: "slider.horizontal.3") {
                    ControlAgentSummary(agent: agent)
                }
                Divider()
                ControlBlock(title: tr("Memory"), icon: "bookmark") {
                    if agent.memory.isEmpty {
                        Text(tr("No pinned memory.")).foregroundStyle(.secondary)
                    }
                    ForEach(agent.memory, id: \.self) { ControlReference(ref: $0, nav: nav) }
                }
                ControlBlock(title: tr("Allowed sources"), icon: "lock") {
                    if let pins = agent.allowed {
                        if pins.isEmpty { Text(tr("No inputs allowed.")).foregroundStyle(.secondary) }
                        ForEach(pins, id: \.self) { ControlReference(ref: $0, nav: nav) }
                    } else {
                        Text(tr("Limited to the sources reviewed for each run and the displayed memory."))
                            .foregroundStyle(.secondary)
                    }
                }
                Divider()
                ControlReference(ref: item.ref, nav: nav)
            }.padding(20)
        }
    }

    @ViewBuilder private var actions: some View {
        Button(tr("Edit…")) { nav.edit(item) }.keyboardShortcut("e", modifiers: [.option, .command])
            .accessibilityIdentifier("control.editAgent")
        Button(tr("Duplicate…")) { nav.edit(item, duplicate: true) }.accessibilityIdentifier("control.copyAgent")
        Button(tr("Export…")) { nav.export(item.ref, name: "Agent") }.accessibilityIdentifier("control.exportAgent")
        Button(tr("Build Workflow…")) { nav.editWorkflow(using: item) }
            .buttonStyle(.borderedProminent).disabled(!item.value.enabled)
            .accessibilityIdentifier("control.fromAgent")
    }
}

struct ControlGraphDetail: View {
    let nav: ControlNavigator
    let item: SavedWorkflow
    private var graph: WorkflowDefinition { item.value }
    private var current: Bool {
        item.links.allSatisfy { pin in nav.host.agents.contains { $0.ref == pin && $0.value.enabled } }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ControlHeading(title: graph.name, symbol: "point.3.connected.trianglepath.dotted",
                               caption: fmt("%lld steps · %lld Agents", graph.nodes.count, graph.agentIDs.count))
                ViewThatFits(in: .horizontal) {
                    HStack { editButtons; runButtons }
                    VStack(alignment: .leading, spacing: 10) {
                        HStack { editButtons }
                        HStack { runButtons }
                    }
                }
                if !current {
                    InlineIssue(text: tr("An Agent has changed or is disabled. Check the new settings and save the workflow again."))
                }
                Divider()
                ControlBlock(title: tr("Steps"), icon: "list.bullet.indent") {
                    ForEach(graph.nodes) { node in
                        VStack(alignment: .leading, spacing: 4) {
                            Label(node.name, systemImage: node.kind.editorSymbol).font(.body.weight(.medium))
                            Text(verbatim: node.editorSummary(nav.host.agents.map(\.value))).font(.callout)
                            ForEach(graph.edges.filter { $0.to == node.id }) { edge in
                                if let parent = graph.nodes.first(where: { $0.id == edge.from }) {
                                    Text(verbatim: "↳ " + parent.name + " · " + edge.route.editorTitle + " · " + edge.mapping.editorTitle)
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                if !item.links.isEmpty {
                    Divider()
                    ControlBlock(title: tr("Pinned Agents"), icon: "person.2") {
                        ForEach(item.links, id: \.self) { ControlReference(ref: $0, nav: nav) }
                    }
                }
                Divider()
                ControlBlock(title: tr("Run budget"), icon: "gauge.with.dots.needle.50percent") {
                    ControlBudgetView(budget: graph.budget)
                }
            }.padding(20)
        }
    }

    @ViewBuilder private var editButtons: some View {
        Button(tr("Edit…")) { nav.editWorkflow(item) }.accessibilityIdentifier("control.editWorkflow")
        Button(tr("Duplicate…")) { nav.editWorkflow(item, duplicate: true) }.accessibilityIdentifier("control.copyWorkflow")
        Button(tr("Export…")) { nav.export(item.ref, name: "Workflow") }
            .accessibilityIdentifier("control.exportWorkflow")
    }

    @ViewBuilder private var runButtons: some View {
        Button(tr("Schedule…")) { nav.show(.inputs(item, true)) }
            .disabled(!current).accessibilityIdentifier("control.scheduleWorkflow")
        Button(tr("New Run…"), systemImage: "play.fill") { nav.show(.inputs(item, false)) }
            .buttonStyle(.borderedProminent).disabled(!current).accessibilityIdentifier("control.runWorkflow")
    }
}

struct ControlScheduleDetail: View {
    let nav: ControlNavigator
    let item: SavedSchedule
    private var armed: Bool { nav.host.armed.contains(item.id) }
    @State private var retiring = false

    var body: some View {
        let value = item.value
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ControlHeading(title: value.name, symbol: "calendar.badge.clock",
                               caption: !value.enabled ? tr("Disabled") : armed ? tr("Watching") : tr("Not watching"))
                if value.enabled {
                    HStack {
                        if armed {
                            Button(tr("Stop Watching")) {
                                nav.perform {
                                    await nav.host.schedules.disarm(item.id)
                                    await nav.host.refresh()
                                }
                            }.accessibilityIdentifier("control.disarm")
                        } else {
                            Button(tr("Watch for Approval")) {
                                nav.perform {
                                    try await nav.host.schedules.arm(item.ref)
                                    await nav.host.refresh()
                                }
                            }.buttonStyle(.borderedProminent).accessibilityIdentifier("control.arm")
                            if value.trigger.nextMS != nil {
                                Button(tr("Automatic Local Runs…")) {
                                    nav.perform {
                                        let review = try await nav.host.schedules.localPreview(item.ref)
                                        nav.show(.recurring(review))
                                    }
                                }.accessibilityIdentifier("control.allowLocal")
                            }
                        }
                        Button(tr("Disable…"), role: .destructive) { retiring = true }
                    }
                }
                Text(tr("Keep LifeOS running with this library open. Reopen the rule after a restart to enable watching again. A pending run blocks further triggers."))
                    .font(.callout).foregroundStyle(.secondary)
                Divider()
                LabeledContent(tr("Trigger"), value: value.trigger.title)
                if let due = value.trigger.nextMS, value.enabled {
                    LabeledContent(tr("Next due"), value: controlDate(due).formatted())
                }
                LabeledContent(tr("Issued"), value: value.issued.formatted())
                LabeledContent(tr("Skipped"), value: value.skipped.formatted())
                if let last = value.lastRun {
                    Button(tr("View Last Run")) { nav.select(.runs, last.object) }
                }
                Divider()
                ControlBlock(title: tr("Workflow"), icon: "point.3.connected.trianglepath.dotted") {
                    ControlReference(ref: value.workflow, nav: nav)
                }
                ControlBlock(title: tr("Inputs"), icon: "text.quote") {
                    ForEach(value.inputs, id: \.self) { ControlReference(ref: $0, nav: nav) }
                }
            }.padding(20)
        }
        .confirmationDialog(tr("Disable this schedule and keep its history?"), isPresented: $retiring,
                            titleVisibility: .visible) {
            Button(tr("Disable"), role: .destructive) {
                nav.perform {
                    try await nav.host.schedules.retire(item.ref)
                    await nav.changed(.schedules, id: item.id)
                }
            }
        }
    }
}
