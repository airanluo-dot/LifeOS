import LifeAgent
import LifeCore
import SwiftUI

struct ControlSheets: View {
    let nav: ControlNavigator
    let page: ControlPresentation.Page
    private var host: ControlSession { nav.host }

    @ViewBuilder var body: some View {
        switch page {
        case .agent(let value, let base, let tools):
            AgentEditor(initial: value, library: host.library, tools: tools) { next in
                let saved = try await host.store.save(next, replacing: base)
                await nav.changed(.agents, id: saved.id)
            }
            .environment(\.agentModelGateway, host.modelGateway)
            .environment(\.connectionEpoch, host.permissionEpoch)
        case .workflow(let value, let base, let agents, let tools):
            WorkflowEditor(initial: value, agents: agents.map(\.value), tools: tools) { next in
                let saved = try await host.store.save(next, replacing: base, using: agents.map(\.ref))
                await nav.changed(.workflows, id: saved.id)
            }
        case .inputs(let graph, let scheduled):
            ControlInputs(nav: nav, workflow: graph, scheduled: scheduled)
        case .permission(let ticket): ControlPermission(nav: nav, scope: ControlScope(ticket))
        case .recurring(let preview): ControlPermission(nav: nav, scope: ControlScope(preview))
        case .delivery(let proposal): ControlDelivery(nav: nav, item: proposal).id(proposal.id)
        case .restore(let run): ControlRecovery(nav: nav, saved: run)
        case .reviewCall(let run, let receipt): ControlReconciliation(nav: nav, saved: run, receipt: receipt)
        case .findRun: ControlRunFinder(nav: nav)
        case .history(let run): ControlHistory(nav: nav, saved: run)
        case .incoming(let preview): ControlImportSheet(nav: nav, preview: preview)
        case .outgoing(let value, let name): ControlExportSheet(value: value, name: name)
        }
    }
}

/// Shared, resizable native review sheet. The action row remains visible while
/// long source material or an audit history scrolls.
struct ControlPanel<Content: View, Actions: View>: View {
    let title: String
    let issue: String?
    let busy: Bool
    let content: Content
    let actions: Actions

    init(_ title: String, issue: String? = nil, busy: Bool = false,
         @ViewBuilder content: () -> Content, @ViewBuilder actions: () -> Actions) {
        self.title = title
        self.issue = issue
        self.busy = busy
        self.content = content()
        self.actions = actions()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: title).font(.title2.bold()).padding(18)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) { content }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(18)
            }
            if let issue { InlineIssue(text: issue).padding(.horizontal, 18).padding(.bottom, 12) }
            Divider()
            HStack(spacing: 12) {
                if busy { ProgressView().controlSize(.small) }
                actions
            }.padding(16)
        }
        .frame(minWidth: 584, idealWidth: 680, maxWidth: .infinity,
               minHeight: 360, idealHeight: 590, maxHeight: .infinity)
        .disabled(busy)
        .interactiveDismissDisabled(busy)
    }
}

private struct ControlHistory: View {
    let nav: ControlNavigator
    let saved: SavedRun
    @Environment(\.dismiss) private var dismiss
    @State private var history = [SavedRun]()
    @State private var issue: String?
    @State private var next: Reference?
    @State private var loading = false
    @State private var request = 0

    var body: some View {
        ControlPanel(tr("Run History"), issue: issue) {
            LazyVStack(alignment: .leading, spacing: 14) {
                ForEach(history, id: \.ref) { event in
                    DisclosureGroup {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(verbatim: event.ref.url.absoluteString).font(.caption.monospaced()).textSelection(.enabled)
                            if let error = event.value.error { InlineIssue(text: controlExplanation(error)) }
                            if let approval = event.value.approvalDigest {
                                Text(verbatim: approval).font(.caption.monospaced()).textSelection(.enabled)
                            }
                            ForEach(event.value.steps) { step in
                                LabeledContent(step.name, value: step.state.controlTitle)
                            }
                            ForEach(event.value.receipts) { receipt in
                                ControlCallDetail(receipt: receipt, step: event.value.step(receipt.nodeID)?.name ?? "")
                            }
                            Button(tr("Open Exact Version")) { dismiss(); nav.open(event.ref) }
                        }.padding(.top, 10)
                    } label: {
                        VStack(alignment: .leading) {
                            Text(verbatim: event.value.state.title + " · " + fmt("Attempt %lld", event.value.attempt))
                            Text(controlDate(event.recordedMS), format: .dateTime.year().month().day().hour().minute().second())
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Divider()
                }
            }
        } actions: {
            if next != nil || issue != nil {
                Button(tr("Load Earlier Checkpoints")) { request += 1 }
                    .disabled(loading).accessibilityIdentifier("control.historyEarlier")
            }
            if loading {
                ProgressView().controlSize(.small)
            } else if !history.isEmpty {
                Text(fmt("%lld checkpoints loaded", history.count))
                    .font(.callout).foregroundStyle(.secondary)
                    .accessibilityIdentifier("control.historyCount")
            }
            Spacer()
            Button(tr("Done")) { dismiss() }.keyboardShortcut(.cancelAction).accessibilityIdentifier("control.historyClose")
        }
        .task(id: request) {
            // A fixed cursor keeps the inspection anchored if another window
            // commits more steps while this sheet is open.
            loading = true
            defer { loading = false }
            do {
                let page = try await nav.host.store.historyPage(of: next ?? saved.ref, limit: 12)
                try Task.checkCancellation()
                history.append(contentsOf: page.items)
                next = page.next
                issue = nil
            } catch is CancellationError {
            } catch { issue = controlMessage(error) }
        }
    }
}

private struct ControlRecovery: View {
    let nav: ControlNavigator
    let saved: SavedRun
    @State private var confirmed = false

    var body: some View {
        ActionSheetBody(tr("Recover Interrupted Run…"), confirm: tr("Recover"), enabled: confirmed) {
            let result = try await nav.host.scheduler.recover(saved.ref)
            await nav.changed(.runs, id: result.id)
        } content: {
            Text(tr("Recover only when the previous process has stopped. This invalidates earlier permissions. Unsettled external calls must be reconciled."))
            Text(verbatim: saved.ref.url.absoluteString).textSelection(.enabled).font(.caption.monospaced())
            Toggle(tr("I checked that no other process is running this task."), isOn: $confirmed)
        }
    }
}

private struct ControlReconciliation: View {
    let nav: ControlNavigator
    let saved: SavedRun
    let receipt: ControlReceipt
    @State private var choice = 0
    @State private var proof = ""
    @State private var confirmed = false
    private var valid: Bool {
        choice != 0 && confirmed && !proof.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        proof.utf8.count <= 65_536
    }

    var body: some View {
        ActionSheetBody(tr("Reconcile Delivery"), confirm: tr("Record Decision"), enabled: valid, width: 590) {
            let result = try await nav.host.scheduler.reconcile(saved.ref, operation: receipt.id,
                fingerprint: receipt.fingerprint, performed: choice == 1, proof: Data(proof.utf8))
            await nav.changed(.runs, id: result.id)
        } content: {
            Text(tr("Check the operation ID and request fingerprint against service records. If the outcome is still unknown, cancel this dialog."))
            Text(verbatim: receipt.id.uuidString).font(.body.monospaced()).textSelection(.enabled)
            Text(verbatim: receipt.fingerprint).font(.caption.monospaced()).textSelection(.enabled)
            Picker(tr("Service result"), selection: $choice) {
                Text(tr("Unknown")).tag(0)
                Text(tr("Performed without a usable output · end run")).tag(1)
                Text(tr("Verified not performed · allow a new review")).tag(2)
            }
            TextField(tr("Receipt or verification note"), text: $proof, axis: .vertical).lineLimit(2...4)
            Text(tr("Only a digest of this evidence is recorded. Keep the original receipt separately."))
                .font(.caption).foregroundStyle(.secondary)
            Toggle(tr("I verified the result for this specific operation."), isOn: $confirmed)
        }
    }
}
