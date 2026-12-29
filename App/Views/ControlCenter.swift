import LifeAgent
import LifeCore
import Observation
import SwiftUI

enum ControlSection: String, CaseIterable {
    case runs, agents, workflows, schedules, tools, knowledge, imports

    var title: String {
        switch self {
        case .runs: tr("Runs")
        case .agents: tr("Agents")
        case .workflows: tr("Workflows")
        case .schedules: tr("Schedules")
        case .tools: tr("Tools")
        case .knowledge: tr("Knowledge")
        case .imports: tr("Imports")
        }
    }

    var icon: String {
        switch self {
        case .runs: "list.bullet.indent"
        case .agents: "person.2"
        case .workflows: "point.3.connected.trianglepath.dotted"
        case .schedules: "calendar.badge.clock"
        case .tools: "wrench.and.screwdriver"
        case .knowledge: "books.vertical"
        case .imports: "archivebox"
        }
    }
}

struct ControlPresentation: Identifiable {
    enum Page {
        case agent(AgentDefinition, Reference?, [ToolDefinition])
        case workflow(WorkflowDefinition, Reference?, [SavedAgent], [ToolDefinition])
        case inputs(SavedWorkflow, Bool)
        case permission(ControlTicket)
        case recurring(LocalSchedulePreview)
        case delivery(DeliveryPreview)
        case reviewCall(SavedRun, ControlReceipt)
        case restore(SavedRun)
        case findRun
        case history(SavedRun)
        case incoming(ControlImport)
        case outgoing(ControlBundle, String)
    }
    let id = UUID()
    let page: Page
}

@MainActor
@Observable
final class ControlNavigator {
    let workspace: Workspace
    let session: OpenLibrary
    var host: ControlSession { session.control }
    var section = ControlSection.runs
    private var last: [ControlSection: UUID] = [:]
    var sheet: ControlPresentation?
    var busy = false
    var alert: String?

    init(workspace: Workspace, session: OpenLibrary) {
        self.workspace = workspace
        self.session = session
    }

    var selected: UUID? {
        get { last[section] }
        set { last[section] = newValue }
    }

    func select(_ section: ControlSection, _ id: UUID? = nil) {
        self.section = section
        if let id { selected = id }
    }

    func current<T: Identifiable>(_ items: [T]) -> T? where T.ID == UUID {
        items.first { $0.id == selected } ?? items.first
    }

    func show(_ page: ControlPresentation.Page) { sheet = ControlPresentation(page: page) }

    func open(_ ref: Reference) {
        workspace.open(ref, reason: tr("Agent Control Center"), as: .library)
    }

    func perform(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy, !host.suspended else { return }
        let generation = host.permissionEpoch
        busy = true
        alert = nil
        Task {
            defer { busy = false }
            guard generation == host.permissionEpoch, !host.suspended else { return }
            do { try await operation() }
            catch is CancellationError {}
            catch { alert = controlMessage(error) }
        }
    }

    func changed(_ section: ControlSection, id: UUID) async {
        host.changed()
        await host.refresh()
        select(section, id)
    }

    func edit(_ agent: SavedAgent? = nil, duplicate: Bool = false) {
        let item: AgentDefinition
        if let agent {
            item = duplicate ? agent.value.copy(named: fmt("%@ copy", agent.value.name)) : agent.value
        } else {
            item = AgentDefinition(name: tr("New Agent"), role: tr("Evidence reviewer"),
                                   task: tr("Review only the selected excerpts and cite the original evidence."))
        }
        show(.agent(item, duplicate ? nil : agent?.ref, host.resources.tools))
    }

    func editWorkflow(_ graph: SavedWorkflow? = nil, duplicate: Bool = false, using agent: SavedAgent? = nil) {
        let item: WorkflowDefinition
        if let graph {
            item = duplicate ? graph.value.copy(named: fmt("%@ copy", graph.value.name)) : graph.value
        } else if let agent {
            let node = WorkflowNode(name: agent.value.name, agentID: agent.id)
            item = WorkflowDefinition(name: agent.value.name, nodes: [node])
        } else {
            item = WorkflowDefinition(name: tr("New Workflow"), nodes: [])
        }
        show(.workflow(item, duplicate ? nil : graph?.ref, host.agents, host.resources.tools))
    }

    func prepare(_ run: SavedRun) {
        perform { [self] in
            let ticket = try await host.scheduler.preview(run.ref)
            guard workspace.session === session, workspace.context.browsing == .control else {
                await host.scheduler.discard(ticket)
                return
            }
            show(.permission(ticket))
        }
    }

    func importFile() {
        perform { [self] in
            guard let url = await FilePanels.files(tr("Choose a JSON, YAML, Markdown, CSV or ZIP control document.")).first
            else { return }
            guard let type = ExchangeFormat(pathExtension: url.pathExtension) else { throw ControlFailure.invalidExchange }
            let store = host.store
            let preview = try await Task.detached(priority: .userInitiated) {
                try FileAccess.scoped(url) {
                    let props = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                    guard props.isRegularFile == true, props.isSymbolicLink != true, let size = props.fileSize,
                          size <= ControlExchange.maximumFileBytes else { throw WorkspaceError.invalidFile }
                    let handle = try FileHandle(forReadingFrom: url)
                    defer { try? handle.close() }
                    let data = try handle.read(upToCount: ControlExchange.maximumFileBytes + 1) ?? Data()
                    return try store.reviewImport(data, as: type)
                }
            }.value
            guard workspace.session === session else { throw WorkspaceError.stale }
            show(.incoming(preview))
        }
    }

    func export(_ ref: Reference, name: String, outputs: Bool = false) {
        perform { [self] in
            let value = try await host.store.bundle(for: ref, includeOutputs: outputs)
            show(.outgoing(value, name))
        }
    }

    func study(using profile: ModelProfile = .init()) {
        perform { [self] in
            let store = host.store
            let preview = try await Task.detached(priority: .userInitiated) {
                guard !profile.isRemote else { throw ControlFailure.invalidScope }
                return try store.reviewImport(ControlBundle.study(profile: profile).encoded(as: .json), as: .json)
            }.value
            show(.incoming(preview))
        }
    }

    func openRun(_ id: UUID, output: Reference? = nil, version: Reference? = nil) {
        perform { [self] in
            try await host.includeRun(id, output: output, version: version)
            select(.runs, id)
        }
    }

    private func openRecord(_ ref: Reference) {
        perform { [self] in
            let record = try await host.library.read(ref.latest)
            guard record.ref == ref else { throw ControlFailure.stalePreview }
            switch record.kind {
            case ControlKind.agent: select(.agents, record.id)
            case ControlKind.workflow: select(.workflows, record.id)
            case ControlKind.schedule: select(.schedules, record.id)
            case ControlKind.imported: select(.imports, record.id)
            case ControlKind.run:
                try await host.includeRun(record.id, version: record.ref)
                select(.runs, record.id)
            default: throw ControlFailure.unavailable
            }
        }
    }

    func followCommand() {
        guard let command = workspace.controlCommand, sheet == nil, !busy else { return }
        workspace.controlCommand = nil
        switch command.action {
        case .newAgent: edit()
        case .newWorkflow: editWorkflow()
        case .importFile: importFile()
        case .record(let ref): openRecord(ref)
        case .origin(let run, let output): openRun(run, output: output)
        }
    }
}

struct ControlCenter: View {
    @State private var nav: ControlNavigator
    private var host: ControlSession { nav.host }

    init(workspace: Workspace, session: OpenLibrary) {
        _nav = State(initialValue: ControlNavigator(workspace: workspace, session: session))
    }

    var body: some View {
        @Bindable var state = nav
        GeometryReader { proxy in
            let compact = proxy.size.width < 680
            VStack(spacing: 0) {
                header(compact)
                Divider()
                if let error = nav.alert ?? host.issue { warning(error) }
                if let proposal = host.deliveries.first { delivery(proposal) }
                HStack(spacing: 0) {
                    if !compact {
                        navigation.frame(width: min(242, max(186, proxy.size.width * 0.235)))
                        Divider()
                    }
                    VStack(spacing: 0) {
                        if compact { selectionMenu }
                        content.frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("control.center")
        .disabled(host.suspended)
        .sheet(item: $state.sheet) { item in
            ControlSheets(nav: nav, page: item.page)
                .id(item.id)
                .disabled(host.suspended)
        }
        .onChange(of: host.permissionEpoch) { _, _ in
            switch nav.sheet?.page {
            case .permission, .recurring, .delivery, .reviewCall, .restore: nav.sheet = nil
            default: break
            }
        }
        .task {
            await host.show(window: nav.workspace.window)
            nav.followCommand()
        }
        .onDisappear { host.hide(window: nav.workspace.window) }
        .onChange(of: nav.workspace.controlCommand) { nav.followCommand() }
        .onChange(of: nav.sheet?.id) { nav.followCommand() }
        .onChange(of: nav.busy) { nav.followCommand() }
        .onChange(of: host.deliveries.first?.id) { _, current in
            if let current, let proposal = host.deliveries.first, nav.sheet == nil,
               proposal.id == current, nav.section == .runs, nav.selected == proposal.runID,
               nav.workspace.session === nav.session {
                nav.show(.delivery(proposal))
            }
        }
    }

    private func header(_ compact: Bool) -> some View {
        HStack(spacing: 12) {
            if compact {
                Menu {
                    ForEach(ControlSection.allCases, id: \.self, content: sectionButton)
                } label: { Label(nav.section.title, systemImage: nav.section.icon) }
                .fixedSize().accessibilityIdentifier("control.sections")
            } else {
                Text(tr("Agent Control Center")).font(.title2.weight(.semibold)).lineLimit(1)
                if !host.active.isEmpty {
                    ProgressView().controlSize(.small)
                    Text(fmt("%lld running", host.active.count)).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if nav.busy { ProgressView().controlSize(.small) }
            Button { nav.show(.findRun) } label: {
                Label(tr("Find a Run"), systemImage: "magnifyingglass")
            }
            .labelStyle(.iconOnly).buttonStyle(.borderless)
            .help(tr("Find a Run"))
            .keyboardShortcut("f", modifiers: [.command, .shift])
            .disabled(nav.busy)
            .accessibilityIdentifier("control.findRun")
            Button { Task { await host.refresh() } } label: {
                Label(tr("Refresh"), systemImage: "arrow.clockwise")
            }.labelStyle(.iconOnly).buttonStyle(.borderless).help(tr("Refresh"))
            Menu {
                Button(tr("New Agent…"), systemImage: "person.badge.plus") { nav.edit() }
                    .accessibilityIdentifier("control.newAgent")
                Button(tr("New Workflow…"), systemImage: "plus.rectangle.on.rectangle") { nav.editWorkflow() }
                    .accessibilityIdentifier("control.newWorkflow")
                Button(tr("Study Review Example…"), systemImage: "text.book.closed") { nav.study() }
                    .accessibilityIdentifier("control.newStudy")
                Divider()
                Button(tr("Import Definitions…"), systemImage: "square.and.arrow.down") { nav.importFile() }
                    .accessibilityIdentifier("control.import")
            } label: {
                Label(tr("New"), systemImage: "plus")
            }
            .fixedSize().menuStyle(.button).buttonStyle(.glassProminent)
            .disabled(nav.busy)
            .accessibilityIdentifier("control.new")
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
    }

    private func warning(_ issue: String) -> some View {
        HStack {
            InlineIssue(text: issue)
            Spacer()
            Button(tr("Dismiss")) { nav.alert = nil; host.issue = nil }
        }.padding(10)
    }

    private func delivery(_ proposal: DeliveryPreview) -> some View {
        HStack {
            Label(tr("A model request needs your approval."), systemImage: "hand.raised")
            Spacer()
            Button(tr("Review Delivery…")) { nav.show(.delivery(proposal)) }
                .accessibilityIdentifier("control.reviewDelivery")
        }.padding(.horizontal).padding(.vertical, 10)
        .background(.regularMaterial)
    }

    private var navigation: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(ControlSection.allCases, id: \.self) { sectionButton($0) }
                }.padding(8)
            }
            .frame(maxHeight: 252)
            if ![.tools, .knowledge].contains(nav.section) {
                Divider()
                Text(nav.section.title).font(.headline).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.top, 12)
                List(selection: Binding(get: { nav.selected ?? choices.first?.id }, set: { nav.selected = $0 })) {
                    ForEach(choices) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: item.label).lineLimit(2)
                            Text(verbatim: item.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .tag(item.id)
                        .accessibilityElement(children: .combine)
                    }
                    if nav.section == .runs && host.hasEarlier {
                        Button(tr("Load Earlier Runs")) { Task { await host.earlier() } }
                    }
                }
                .listStyle(.inset)
                .id(nav.section)
            } else { Spacer(minLength: 0) }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func sectionButton(_ section: ControlSection) -> some View {
        Button { nav.select(section) } label: {
            HStack {
                Label(section.title, systemImage: section.icon)
                Spacer()
                if section == .runs && !host.active.isEmpty { Text(host.active.count, format: .number) }
            }
            .lineLimit(1).padding(.horizontal, 9).padding(.vertical, 6)
            .contentShape(Rectangle())
            .background(nav.section == section ? Color.accentColor.opacity(0.16) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(nav.section == section ? [.isSelected] : [])
        .accessibilityIdentifier("control.section." + section.rawValue)
    }

    private struct Choice: Identifiable { let id: UUID; let label: String; let subtitle: String }

    private var choices: [Choice] {
        switch nav.section {
        case .runs: host.runs.map {
            Choice(id: $0.id, label: $0.value.name, subtitle: $0.value.state.title + " · " + controlDate($0.recordedMS).formatted())
        }
        case .agents: host.agents.map {
            Choice(id: $0.id, label: $0.value.name, subtitle: $0.value.enabled ? $0.value.profile.model : tr("Disabled"))
        }
        case .workflows: host.workflows.map {
            Choice(id: $0.id, label: $0.value.name, subtitle: fmt("%lld steps", $0.value.nodes.count))
        }
        case .schedules: host.rules.map {
            Choice(id: $0.id, label: $0.value.name, subtitle: $0.value.enabled ? $0.value.trigger.title : tr("Disabled"))
        }
        case .imports: host.imports.map {
            Choice(id: $0.id, label: $0.content.title, subtitle: controlDate($0.recordedMS).formatted())
        }
        case .tools, .knowledge: []
        }
    }

    @ViewBuilder private var selectionMenu: some View {
        if let entry = nav.current(choices) {
            HStack {
                Menu {
                    ForEach(choices) { item in
                        Button { nav.selected = item.id } label: {
                            Text(verbatim: item.label + " · " + item.subtitle)
                        }
                    }
                    if nav.section == .runs && host.hasEarlier {
                        Button(tr("Load Earlier Runs")) { Task { await host.earlier() } }
                    }
                } label: { Text(verbatim: entry.label) }
                Spacer()
            }.padding(10)
            Divider()
        }
    }

    @ViewBuilder private var content: some View {
        switch nav.section {
        case .runs:
            if let run = nav.current(host.runs) { ControlRunDetail(nav: nav, saved: run).id(run.id) }
            else { empty }
        case .agents:
            if let item = nav.current(host.agents) { ControlAgentDetail(nav: nav, item: item) }
            else { empty }
        case .workflows:
            if let item = nav.current(host.workflows) { ControlGraphDetail(nav: nav, item: item) }
            else { empty }
        case .schedules:
            if let item = nav.current(host.rules) { ControlScheduleDetail(nav: nav, item: item) }
            else { empty }
        case .tools: ControlTools(resources: host.resources, onChange: host.changed).id(host.permissionEpoch)
        case .knowledge: ControlKnowledge(resources: host.resources, onChange: host.changed, onOpen: nav.open)
        case .imports:
            if let item = nav.current(host.imports) { ControlArchiveDetail(nav: nav, item: item).id(item.revision) }
            else { empty }
        }
    }

    private var empty: some View {
        ContentUnavailableView {
            Label(nav.section.title, systemImage: nav.section.icon)
        } description: {
            switch nav.section {
            case .runs: Text(tr("Start from a workflow. Each run keeps its source versions, steps and receipts."))
            case .agents: Text(tr("Choose a role, model, memory and tool permissions for your first Agent."))
            case .workflows: Text(tr("Connect steps and define the data each step may receive."))
            case .schedules: Text(tr("Select a workflow and choose Schedule to create a trigger."))
            default: Text(tr("Import a control document to inspect its definitions and archived results."))
            }
        } actions: {
            switch nav.section {
            case .agents: Button(tr("New Agent…")) { nav.edit() }
            case .workflows: Button(tr("New Workflow…")) { nav.editWorkflow() }
            case .imports: Button(tr("Import Definitions…")) { nav.importFile() }
            case .schedules: Button(tr("Workflows")) { nav.select(.workflows) }
            default:
                if let workflow = host.workflows.first {
                    Button(tr("New Run…")) { nav.show(.inputs(workflow, false)) }
                }
                Button(tr("Study Review Example…")) { nav.study() }.accessibilityIdentifier("control.tryStudy")
                Button(tr("New Workflow…")) { nav.editWorkflow() }
            }
        }
    }
}
