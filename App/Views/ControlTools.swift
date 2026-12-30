import LifeAgent
import SwiftUI

/// Keying the pane by the physical copy also discards its pending manifest when
/// the host switches libraries. Running tasks use the scheduler's registry.
struct ControlTools: View {
    let resources: ControlResources
    let onChange: @MainActor () -> Void

    var body: some View {
        ToolManagementPane(resources: resources, onChange: onChange)
            .id(ObjectIdentifier(resources))
    }
}

private struct ToolManagementPane: View {
    let resources: ControlResources
    let onChange: @MainActor () -> Void
    @State private var pending: ControlToolChange?
    @State private var candidates = [ToolDefinition]()
    @State private var releases: [ControlToolChange] = []
    @State private var approvals = Set<ToolCapability>()
    @State private var work: Task<Void, Never>?
    @State private var readIssue: String?
    @State private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let pending {
                review(pending)
            } else if !candidates.isEmpty {
                chooseFromPackage
            } else if !releases.isEmpty {
                versions
            } else {
                library
            }
            if let message = issue ?? readIssue {
                HStack {
                    InlineIssue(text: message)
                    Spacer()
                    if issue != nil {
                        Button(tr("Dismiss"), systemImage: "xmark") { issue = nil }
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                    }
                }
            }
            if work != nil { ProgressView().controlSize(.small) }
        }
        .disabled(work != nil)
        .padding()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("control.tools")
        .task {
            while !Task.isCancelled {
                do {
                    try await resources.refreshTools()
                    readIssue = nil
                } catch is CancellationError { return }
                catch { readIssue = controlToolMessage(error) }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
        .onDisappear { work?.cancel() }
    }

    private var library: some View {
        Group {
            HStack {
                Text(tr("Agent Tools")).font(.title2.bold())
                Spacer()
                Button(tr("Install Tool…"), systemImage: "plus") { chooseTool() }
                    .keyboardShortcut("i", modifiers: [.command, .option])
                    .accessibilityIdentifier("control.tools.install")
            }
            Text(tr("Sessions and requests show live activity in this app. Each run needs its own selection and approval."))
                .font(.callout).foregroundStyle(.secondary)
            List(resources.runtime) { status in
                toolRow(status)
            }
            .listStyle(.inset)
            .disabled(readIssue != nil)
        }
    }

    private func toolRow(_ status: ToolRuntimeStatus) -> some View {
        let item = status.definition
        return VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline) {
                Label {
                    Text(verbatim: item.controlTitle).font(.headline)
                } icon: {
                    Image(systemName: item.isBuiltin ? "wrench.and.screwdriver" : "puzzlepiece.extension")
                }
                Text(verbatim: "v\(item.version)").font(.caption.monospacedDigit())
                Spacer()
                Label(status.controlState, systemImage: status.controlSymbol)
                    .font(.callout).fixedSize()
                    .accessibilityIdentifier("control.tools.state." + item.id)
            }
            Text(verbatim: item.id).font(.callout.monospaced()).textSelection(.enabled)
            Text(fmt("Open sessions %lld · Active requests %lld", status.openSessions, status.activeRequests))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            DisclosureGroup(tr("Capabilities and JSON schemas")) {
                ToolDeclaration(item: item)
            }
            HStack {
                Button(item.enabled ? tr("Disable…") : tr("Enable…")) {
                    perform { pending = try await resources.inspect(item) }
                }
                .accessibilityIdentifier("control.tools.toggle." + item.id)
                if !item.isBuiltin {
                    Button(tr("Previous Versions…")) {
                        perform {
                            let options = try await resources.releases(of: item)
                            if options.isEmpty { issue = tr("This tool has no earlier version in this library.") }
                            releases = options
                        }
                    }
                    Menu(tr("Export Manifest…")) {
                        ForEach(ExchangeFormat.allCases, id: \.rawValue) { format in
                            Button(format == .markdown ? "Markdown" : format.rawValue.uppercased()) {
                                perform {
                                    let bytes = try await Task.detached(priority: .userInitiated) {
                                        try ToolExchange.encode(item, as: format)
                                    }.value
                                    try Task.checkCancellation()
                                    try await FilePanels.export(bytes, name: item.id + "." + format.pathExtension)
                                }
                            }
                        }
                    }
                    Spacer()
                    Button(tr("Uninstall…"), role: .destructive) {
                        perform { pending = try await resources.inspect(item, removing: true) }
                    }
                    .accessibilityIdentifier("control.tools.uninstall." + item.id)
                }
            }
            .buttonStyle(.bordered).controlSize(.small)
        }
        .padding(.vertical, 7)
    }

    private var chooseFromPackage: some View {
        Group {
            Text(tr("Choose an Extension")).font(.title2.bold())
            Text(tr("Only the selected tool will be reviewed. Other definitions in this file stay inactive."))
                .font(.callout).foregroundStyle(.secondary)
            List(candidates) { item in
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: "\(item.name) · v\(item.version)").font(.headline)
                        Text(verbatim: item.id).font(.callout.monospaced())
                        Text(item.controlSummary).font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(tr("Review…")) {
                        perform { pending = try await resources.inspect(manifest: item.manifest()) }
                    }
                    .accessibilityIdentifier("control.tools.candidate." + item.id)
                }
                .padding(.vertical, 5)
            }
            HStack {
                Spacer()
                Button(tr("Cancel")) { clear() }.keyboardShortcut(.cancelAction)
            }
        }
    }

    private var versions: some View {
        Group {
            Text(tr("Previous Versions")).font(.title2.bold())
            List(releases) { release in
                HStack {
                    Text(verbatim: "\(release.item.name) · v\(release.item.version)")
                    Spacer()
                    Button(tr("Review…")) { pending = release }
                }
            }
            HStack {
                Spacer()
                Button(tr("Back")) { clear() }.keyboardShortcut(.cancelAction)
            }
        }
    }

    @ViewBuilder
    private func review(_ request: ControlToolChange) -> some View {
        let item = request.item
        Text(request.controlTitle).font(.title2.bold())
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(verbatim: "\(item.controlTitle) · v\(item.version)").font(.headline)
                Text(verbatim: item.id).font(.callout.monospaced()).textSelection(.enabled)
                if let existing = request.current, existing.version != item.version {
                    Text(fmt("Current version %lld · Proposed version %lld", existing.version, item.version))
                }
                Text(tr("Catalog changes close earlier tool sessions. Existing records, reports and history will remain available."))
                if !request.required.isEmpty {
                    Text(tr("Approve each requested capability. The tool receives no files, network access or authority to run scripts."))
                    ForEach(item.capabilities, id: \.self) { capability in
                        Toggle(capability.controlTitle, isOn: approval(for: capability))
                            .accessibilityIdentifier("control.tools.grant." + capability.rawValue)
                    }
                }
                ToolDeclaration(item: item)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, 6)
        }
        Divider()
        HStack {
            Spacer()
            Button(tr("Cancel")) { clear() }.keyboardShortcut(.cancelAction)
            Button(request.controlTitle, role: request.action == .uninstall ? .destructive : nil) {
                let grants = approvals
                perform {
                    try await resources.apply(request, approved: grants)
                    clear()
                    onChange()
                    try await resources.refreshTools()
                }
            }
            .disabled(approvals != request.required)
            .accessibilityIdentifier("control.tools.confirm")
        }
    }

    private func approval(for capability: ToolCapability) -> Binding<Bool> {
        Binding(get: { approvals.contains(capability) }, set: { value in
            if value { approvals.insert(capability) } else { approvals.remove(capability) }
        })
    }

    private func clear() {
        pending = nil
        approvals.removeAll()
        releases.removeAll()
        candidates.removeAll()
        issue = nil
    }

    private func chooseTool() {
        perform {
            guard let url = await FilePanels.files(tr("Choose a JSON tool manifest or a LifeOS control document.")).first
            else { return }
            try Task.checkCancellation()
            let options = try await Task.detached(priority: .userInitiated) {
                guard let format = ExchangeFormat(pathExtension: url.pathExtension) else { throw ExchangeError.malformed }
                let data = try FileAccess.read(url, limit: ControlExchange.maximumFileBytes)
                return try ToolExchange.candidates(data, as: format)
            }.value
            try Task.checkCancellation()
            if options.count == 1 {
                pending = try await resources.inspect(manifest: options[0].manifest())
            } else { candidates = options }
        }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard work == nil else { return }
        issue = nil
        work = Task {
            defer { work = nil }
            do { try await action() }
            catch is CancellationError { return }
            catch { issue = controlToolMessage(error) }
        }
    }
}

private struct ToolDeclaration: View {
    let item: ToolDefinition

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: "\(item.operationName) · API \(item.api) · \(tr("Schema")) \(item.schema)")
                .font(.callout.monospaced()).textSelection(.enabled)
            Text(item.controlSummary)
            ForEach(item.capabilities, id: \.self) { capability in
                Label(capability.controlTitle, systemImage: "lock")
            }
            if let limit = item.maxResults { Text(fmt("Up to %lld lines", limit)) }
            if let sensitive = item.caseSensitive {
                Text(sensitive ? tr("Case sensitive") : tr("Ignore case"))
            }
            schema(tr("Model input schema"), data: item.inputSchema)
            schema(tr("Model output schema"), data: item.outputSchema)
            if !item.isBuiltin, let data = try? item.manifest() {
                schema(tr("Original manifest"), data: data)
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 6)
    }

    private func schema(_ title: String, data: Data) -> some View {
        DisclosureGroup(title) {
            Text(verbatim: String(decoding: data, as: UTF8.self))
                .font(.caption.monospaced()).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
