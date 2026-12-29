import LifeAgent
import LifeCore
import SwiftUI

private struct ControlBundleContents: View {
    let value: ControlBundle

    var body: some View {
        HStack(spacing: 14) {
            Label(value.agents.count.formatted(), systemImage: "person.2").help(tr("Agents"))
            Label(value.workflows.count.formatted(), systemImage: "point.3.connected.trianglepath.dotted").help(tr("Workflows"))
            Label(value.tools.count.formatted(), systemImage: "wrench.and.screwdriver").help(tr("Tools"))
            Label(value.runs.count.formatted(), systemImage: "list.bullet.indent").help(tr("Runs"))
            Label(value.artifacts.count.formatted(), systemImage: "doc.text").help(tr("Outputs"))
        }
        .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
        ForEach(value.agents) { item in
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 7) {
                    ControlAgentSummary(agent: item)
                    ForEach(item.pins, id: \.self) { pin in
                        Text(verbatim: pin.url.absoluteString).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }.padding(.top, 6)
            } label: {
                Label(item.name, systemImage: "person.crop.circle")
            }
        }
        ForEach(value.workflows) { graph in
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(graph.nodes) { node in
                        Label(node.name, systemImage: node.kind.editorSymbol).font(.subheadline.bold())
                        Text(verbatim: node.editorSummary(value.agents))
                        if !node.instruction.isEmpty { Text(verbatim: node.instruction) }
                        if node.kind == .tool { Text(verbatim: node.arguments).font(.caption.monospaced()) }
                        ForEach(graph.edges.filter { $0.to == node.id }) { edge in
                            if let prior = graph.nodes.first(where: { $0.id == edge.from }) {
                                Text(verbatim: prior.name + " · " + edge.route.editorTitle + " · " + edge.mapping.editorTitle)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    ControlBudgetView(budget: graph.budget)
                }.padding(.top, 8)
            } label: {
                Label(graph.name, systemImage: "point.3.connected.trianglepath.dotted")
            }
        }
        ForEach(value.tools, id: \.manifest) { item in
            if let tool = try? item.definition() {
                DisclosureGroup {
                    Text(verbatim: item.manifest).font(.callout.monospaced()).textSelection(.enabled)
                } label: {
                    Label(tool.controlTitle + " · v" + String(tool.version), systemImage: "wrench.and.screwdriver")
                }
            }
        }
        ForEach(value.runs) { run in
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: run.id.uuidString).font(.caption.monospaced()).textSelection(.enabled)
                    ForEach(run.steps) { step in LabeledContent(step.name, value: step.state.controlTitle) }
                    ControlBudgetView(budget: run.budget, spend: run.spend)
                    ForEach(run.receipts) { receipt in
                        ControlCallDetail(receipt: receipt, step: run.step(receipt.nodeID)?.name ?? "")
                    }
                }.padding(.top, 8)
            } label: {
                Label(run.name + " · " + run.state.title, systemImage: "clock.arrow.circlepath")
            }
        }
        ForEach(value.artifacts, id: \.record.ref) { item in
            DisclosureGroup {
                Text(verbatim: item.record.content.text).textSelection(.enabled)
                ForEach(item.record.content.links, id: \.self) { link in
                    Text(verbatim: link.url.absoluteString).font(.caption.monospaced()).textSelection(.enabled)
                }
            } label: {
                Label(item.record.content.title, systemImage: "doc.text")
            }
        }
    }
}

struct ControlImportSheet: View {
    let nav: ControlNavigator
    let preview: ControlImport
    @Environment(\.dismiss) private var dismiss
    @State private var approved = false
    @State private var issue: String?
    @State private var busy = false

    var body: some View {
        ControlPanel(tr("Review Import"), issue: issue, busy: busy) {
            Text(tr("Definitions will be copied with new identities. Imported history is unverified and read-only. Tools must be installed and approved separately."))
            if !preview.needsRebinding.isEmpty {
                InlineIssue(text: tr("Agents with private bindings or remote endpoints will be disabled. Rebind sources and check the model before enabling them."))
            }
            Text(verbatim: preview.checksum).font(.caption.monospaced()).textSelection(.enabled)
            Divider()
            ControlBundleContents(value: preview.bundle)
            Divider()
            Toggle(tr("Keep this file in the library and copy the listed definitions."), isOn: $approved)
                .accessibilityIdentifier("control.acceptImport")
        } actions: {
            Spacer()
            Button(tr("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
            Button(tr("Import")) { install() }
                .disabled(!approved).buttonStyle(.borderedProminent)
                .accessibilityIdentifier("control.install")
        }
    }

    private func install() {
        busy = true
        Task {
            defer { busy = false }
            do {
                let result = try await nav.host.store.install(preview)
                if let graph = result.workflows.first {
                    await nav.changed(.workflows, id: graph.object)
                } else if let worker = result.agents.first {
                    await nav.changed(.agents, id: worker.object)
                } else { await nav.changed(.imports, id: result.archive.object) }
                dismiss()
            } catch { issue = controlMessage(error) }
        }
    }
}

struct ControlExportSheet: View {
    let value: ControlBundle
    let name: String
    @Environment(\.dismiss) private var dismiss
    @State private var format = ExchangeFormat.json
    @State private var approved = false
    @State private var busy = false
    @State private var issue: String?

    var body: some View {
        ControlPanel(tr("Review Export"), issue: issue, busy: busy) {
            Picker(tr("Format"), selection: $format) {
                ForEach(ExchangeFormat.allCases, id: \.rawValue) { item in
                    Text(verbatim: item == .markdown ? "Markdown" : item.rawValue.uppercased()).tag(item)
                }
            }.pickerStyle(.segmented).accessibilityIdentifier("control.format")
            Text(tr("The file is unencrypted. Check instructions, service URLs, pinned references, receipts and any output text before sharing. No active grants or Keychain credentials are included."))
            Divider()
            ControlBundleContents(value: value)
            Divider()
            Toggle(tr("Export these items to a file I choose."), isOn: $approved)
                .accessibilityIdentifier("control.allowExport")
        } actions: {
            Spacer()
            Button(tr("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
            Button(tr("Save As…")) { save() }.buttonStyle(.borderedProminent).disabled(!approved)
                .accessibilityIdentifier("control.saveExport")
        }
    }

    private func save() {
        busy = true
        let selected = format
        Task {
            defer { busy = false }
            do {
                let bytes = try await Task.detached(priority: .userInitiated) { [value] in
                    try value.encoded(as: selected)
                }.value
                let file = "LifeOS-" + name + "." + selected.pathExtension
                guard let url = await FilePanels.output(name: file, message: tr("Choose where to save this file.")) else { return }
                guard ExchangeFormat(pathExtension: url.pathExtension) == selected else { throw ControlFailure.invalidExchange }
                try await Task.detached(priority: .userInitiated) {
                    try FileAccess.scoped(url) { try bytes.write(to: url, options: .atomic) }
                }.value
                dismiss()
            } catch { issue = controlMessage(error) }
        }
    }
}

struct ControlArchiveDetail: View {
    let nav: ControlNavigator
    let item: Record
    @State private var value: ControlBundle?
    @State private var issue: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                ControlHeading(title: item.content.title, symbol: "archivebox",
                               caption: controlDate(item.recordedMS).formatted())
                Text(tr("This is an unverified imported snapshot. Its receipts cannot authorize, resume or confirm a local run."))
                    .font(.callout).foregroundStyle(.secondary)
                if let issue { InlineIssue(text: issue) }
                else if let value {
                    HStack {
                        Button(tr("Export…")) { nav.show(.outgoing(value, "Archive")) }
                        Button(tr("Save Original…")) {
                            nav.perform {
                                let bytes = try await nav.host.library.original(item.ref)
                                let ext = item.content.fields["exchange"].flatMap(ExchangeFormat.init(rawValue:))?.pathExtension
                                try await FilePanels.export(bytes, name: "LifeOS-Original." + (ext ?? "json"))
                            }
                        }
                    }
                    Divider()
                    ControlBundleContents(value: value)
                    ForEach(value.tools, id: \.manifest) { file in
                        if let definition = try? file.definition(), !definition.isBuiltin {
                            Button(fmt("Save %@ Manifest…", definition.id)) {
                                nav.perform {
                                    try await FilePanels.export(Data(file.manifest.utf8), name: definition.id + ".json")
                                }
                            }
                        }
                    }
                    Divider()
                    ControlReference(ref: item.ref, nav: nav)
                } else { ProgressView() }
            }.padding(20)
        }
        .task(id: item.ref) {
            do { value = try await nav.host.store.bundle(for: item.ref) }
            catch { issue = controlMessage(error) }
        }
    }
}
