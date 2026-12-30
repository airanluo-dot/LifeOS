import LifeAgent
import LifeCore
import SwiftUI

struct ControlRunDetail: View {
    let nav: ControlNavigator
    let saved: SavedRun
    private var run: WorkflowRun { saved.value }
    @State private var folded = Set<UUID>()
    @State private var expanded = Set<UUID>()
    @State private var cancel = false
    @State private var mode = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                ControlHeading(title: run.name, symbol: symbol,
                               caption: run.state.title + " · " + controlDate(run.updatedMS).formatted())
                runActions
                if let message = run.error {
                    InlineIssue(text: controlExplanation(message))
                }
                if let retry = run.retryMS {
                    LabeledContent(tr("Earliest retry"), value: controlDate(retry).formatted(date: .numeric, time: .standard))
                }
                if !run.unsettled.isEmpty && run.state == .reconciling {
                    unresolved
                }
                controls
                Picker(tr("Run details"), selection: $mode) {
                    Text(tr("Steps")).tag(0).accessibilityIdentifier("control.mode.steps")
                    Text(tr("Receipts")).tag(1).accessibilityIdentifier("control.mode.receipts")
                    Text(tr("Outputs")).tag(2).accessibilityIdentifier("control.mode.outputs")
                    Text(tr("Usage")).tag(3).accessibilityIdentifier("control.mode.usage")
                }
                .pickerStyle(.segmented).labelsHidden().accessibilityIdentifier("control.runMode")
                switch mode {
                case 1: calls
                case 2: artifacts
                case 3: usage
                default: tree
                }
                Divider()
                DisclosureGroup(tr("Inputs and versions")) {
                    VStack(alignment: .leading, spacing: 9) {
                        ControlReference(ref: run.workflow, nav: nav)
                        if let schedule = run.schedule { ControlReference(ref: schedule, nav: nav) }
                        ForEach(run.inputs, id: \.self) { ControlReference(ref: $0, nav: nav) }
                    }.padding(.top, 8)
                }
                Text(verbatim: run.id.uuidString).textSelection(.enabled).font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }.padding(20)
        }
        .confirmationDialog(tr("Cancel this run and keep completed steps?"), isPresented: $cancel,
                            titleVisibility: .visible) {
            Button(tr("Cancel Run"), role: .destructive) {
                nav.perform { try await nav.host.stop(saved, pause: false) }
            }
        } message: {
            Text(tr("A delivery already in progress may still need reconciliation."))
        }
    }

    private var symbol: String {
        switch run.state {
        case .completed: "checkmark.circle"
        case .cancelled: "stop.circle"
        case .failed, .partial: "exclamationmark.circle"
        case .running, .queued: "play.circle"
        case .awaitingApproval: "hand.raised"
        case .waitingExternal: "clock"
        case .paused: "pause.circle"
        case .reconciling: "questionmark.circle"
        }
    }

    private var runActions: some View {
        ViewThatFits(in: .horizontal) {
            HStack { operators; more }
            VStack(alignment: .leading, spacing: 9) {
                HStack { operators }
                HStack { more }
            }
        }
    }

    @ViewBuilder private var operators: some View {
        if nav.host.active.contains(run.id) {
            Button(tr("Pause"), systemImage: "pause.fill") {
                nav.perform { try await nav.host.stop(saved, pause: true) }
            }.accessibilityIdentifier("control.pause")
            cancelButton
        } else if run.state == .running {
            Button(tr("Recover Interrupted Run…")) { nav.show(.restore(saved)) }
                .accessibilityIdentifier("control.recover")
        } else if run.canRetry {
            TimelineView(.periodic(from: Date(), by: 1)) { clock in
                Button(approvalTitle, systemImage: "play.fill") { nav.prepare(saved) }
                    .buttonStyle(.borderedProminent)
                    .disabled(nav.busy || controlDate(run.retryMS ?? 0) > clock.date)
                    .accessibilityIdentifier("control.approveRun")
            }.fixedSize()
            cancelButton
        }
    }

    private var approvalTitle: String {
        if run.pendingApproval != nil { return tr("Review Decision…") }
        if run.state == .failed || run.state == .partial { return tr("Review Retry…") }
        return run.attempt == 0 ? tr("Review and Start…") : tr("Review and Resume…")
    }

    private var cancelButton: some View {
        Button(tr("Cancel Run"), systemImage: "stop.fill", role: .destructive) { cancel = true }
            .accessibilityIdentifier("control.cancel")
    }

    @ViewBuilder private var more: some View {
        Button(tr("History…")) { nav.show(.history(saved)) }.accessibilityIdentifier("control.history")
        Menu(tr("Export")) {
            Button(tr("Run and Definitions…")) { nav.export(saved.ref, name: "Run") }
            Button(tr("Run with All Outputs…")) { nav.export(saved.ref, name: "Run", outputs: true) }
                .accessibilityIdentifier("control.exportRun")
            Button(tr("Workflow Only…")) { nav.export(run.workflow, name: "Workflow") }
        }.fixedSize().accessibilityIdentifier("control.runExport")
    }

    private var controls: some View {
        let finished = run.steps.filter { $0.state.finished }.count
        return VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: Double(finished), total: Double(run.steps.count)) {
                HStack {
                    Text(fmt("%lld of %lld steps settled", finished, run.steps.count))
                        .accessibilityIdentifier("control.runProgress")
                    Spacer()
                    Text(fmt("Attempt %lld", run.attempt))
                }.font(.callout).foregroundStyle(.secondary)
            }
            if nav.host.active.contains(run.id) {
                Text(tr("Keep the library open during execution. Sleep pauses active work."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let pending = run.pendingApproval {
                Label(pending.name, systemImage: "person.fill.questionmark")
                    .foregroundStyle(.secondary).accessibilityIdentifier("control.awaitingDecision")
            }
            if run.state == .completed {
                Label(tr("Run complete"), systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green).accessibilityIdentifier("control.completed")
            }
        }
    }

    private var tree: some View {
        LazyVStack(alignment: .leading, spacing: 6) {
            ForEach(ControlTaskLine.visible(run, folded: folded)) { row in
                let step = row.step
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        if row.children > 0 {
                            Button {
                                if !folded.insert(row.id).inserted { folded.remove(row.id) }
                            } label: {
                                Image(systemName: folded.contains(row.id) ? "chevron.right" : "chevron.down")
                                    .frame(width: 14, height: 18).contentShape(Rectangle())
                            }.buttonStyle(.plain).accessibilityLabel(folded.contains(row.id) ? tr("Expand") : tr("Collapse"))
                        } else { Color.clear.frame(width: 14, height: 18).accessibilityHidden(true) }
                        Button {
                            if !expanded.insert(row.id).inserted { expanded.remove(row.id) }
                        } label: {
                            HStack {
                                Label(step.name, systemImage: step.kind.editorSymbol).lineLimit(2)
                                Spacer()
                                if step.state == .running { ProgressView().controlSize(.small) }
                                Text(step.state.controlTitle).font(.callout).foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).accessibilityIdentifier("control.step." + step.id.uuidString)
                        if let output = step.output {
                            Button { nav.open(output) } label: { Image(systemName: "arrow.up.right.square") }
                                .buttonStyle(.borderless)
                                .accessibilityLabel(fmt("Open Output · %@", step.name))
                                .accessibilityIdentifier("control.output." + step.id.uuidString)
                        }
                    }
                    if let error = step.error { InlineIssue(text: controlExplanation(error)) }
                    if expanded.contains(row.id) {
                        ControlStepDetail(nav: nav, run: run, step: step)
                    }
                    if let text = nav.host.provisional[run.id]?[step.id]?.text, !text.isEmpty, step.state == .running {
                        VStack(alignment: .leading) {
                            Text(tr("Streaming · not yet validated")).font(.caption).foregroundStyle(.secondary)
                            Text(verbatim: String(text.suffix(800))).font(.callout.monospaced()).lineLimit(6)
                        }
                    }
                }
                .padding(.vertical, 7).padding(.leading, min(CGFloat(row.level) * 14, 112))
                Divider()
            }
        }
    }

    private var unresolved: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(run.unsettled) { receipt in
                HStack {
                    Text(verbatim: receipt.name).lineLimit(1)
                    Spacer()
                    Button(tr("Reconcile…")) { nav.show(.reviewCall(saved, receipt)) }
                        .accessibilityIdentifier("control.reconcile")
                }
                Text(verbatim: receipt.fingerprint).font(.caption.monospaced()).textSelection(.enabled)
            }
        }
    }

    private var calls: some View {
        LazyVStack(alignment: .leading, spacing: 12) {
            if run.receipts.isEmpty { Text(tr("No calls recorded.")).foregroundStyle(.secondary) }
            ForEach(run.receipts.reversed()) { receipt in
                ControlCallDetail(receipt: receipt, step: run.step(receipt.nodeID)?.name ?? "")
                    .accessibilityIdentifier("control.call." + receipt.id.uuidString)
                Divider()
            }
            if let hash = run.approvalDigest {
                Text(tr("Latest approval fingerprint")).font(.subheadline.bold())
                Text(verbatim: hash).textSelection(.enabled).font(.caption.monospaced())
                ForEach(run.approvedTools, id: \.self) { name in
                    Text(verbatim: name).textSelection(.enabled).font(.caption.monospaced())
                }
            }
        }
    }

    private var artifacts: some View {
        LazyVStack(alignment: .leading, spacing: 10) {
            if run.outputs.isEmpty { Text(tr("No outputs yet.")).foregroundStyle(.secondary) }
            ForEach(run.outputs.reversed(), id: \.self) { ref in
                ControlReference(ref: ref, nav: nav)
                Divider()
            }
        }
    }

    private var usage: some View {
        VStack(alignment: .leading, spacing: 14) {
            ControlBudgetView(budget: run.budget, spend: run.spend)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("control.usage")
            Text(tr("Measured usage comes from provider receipts. Estimated tokens are covered by the reservation. Prices are in USD. Unknown charges are never shown as zero."))
                .font(.callout).foregroundStyle(.secondary)
            ForEach(ControlModelTotal.aggregate(run)) { total in
                Divider()
                ControlBlock(title: total.id.model, icon: "cpu") {
                    Text(verbatim: total.id.provider.agentTitle).foregroundStyle(.secondary)
                    LabeledContent(tr("Model calls"), value: total.calls.formatted())
                    LabeledContent(tr("Completed calls"), value: total.completed.formatted())
                    LabeledContent(tr("Measured input / output tokens"),
                                   value: total.measuredInput.formatted() + " / " + total.measuredOutput.formatted())
                    LabeledContent(tr("Estimated tokens"), value: total.estimatedTokens.formatted())
                    LabeledContent(tr("Reserved tokens"), value: total.reservedTokens.formatted())
                    if let reported = total.reportedCost {
                        LabeledContent(tr("Reported cost"), value: controlMoney(reported))
                    }
                    if let estimated = total.estimatedCost {
                        LabeledContent(tr("Estimated cost"), value: controlMoney(estimated))
                    }
                    if total.unknownPrices > 0 {
                        LabeledContent(tr("Calls without pricing"), value: total.unknownPrices.formatted())
                    }
                    LabeledContent(tr("Cost against budget"), value: controlMoney(total.budgetCost))
                }
            }
        }
    }
}

private struct ControlStepDetail: View {
    let nav: ControlNavigator
    let run: WorkflowRun
    let step: StepRun

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(fmt("Attempt %lld · Pass %lld", step.attempt, step.iteration)).foregroundStyle(.secondary)
            if let start = step.startedMS { LabeledContent(tr("Started"), value: controlDate(start).formatted()) }
            if let end = step.finishedMS { LabeledContent(tr("Finished"), value: controlDate(end).formatted()) }
            if let branch = step.branch { LabeledContent(tr("Condition"), value: branch ? tr("True") : tr("False")) }
            if let output = step.output { ControlReference(ref: output, nav: nav) }
            if !step.sources.isEmpty {
                DisclosureGroup(tr("Sources")) {
                    ForEach(step.sources, id: \.self) { ControlReference(ref: $0, nav: nav) }
                }
            }
            ForEach(run.receipts.filter { $0.nodeID == step.id }) { item in
                ControlCallDetail(receipt: item, step: step.name)
            }
        }.font(.callout).padding(.leading, 20)
    }
}

struct ControlCallDetail: View {
    let receipt: ControlReceipt
    let step: String

    private func identifier(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: label).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: value).font(.caption.monospaced()).textSelection(.enabled)
        }.accessibilityElement(children: .combine)
    }

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 7) {
                if let provider = receipt.provider { LabeledContent(tr("Provider"), value: provider.agentTitle) }
                LabeledContent(tr("Attempt"), value: receipt.attempt.formatted())
                LabeledContent(tr("Started"), value: controlDate(receipt.startedMS).formatted(date: .abbreviated, time: .standard))
                if let finished = receipt.finishedMS {
                    LabeledContent(tr("Finished"), value: controlDate(finished).formatted(date: .abbreviated, time: .standard))
                }
                LabeledContent(tr("Input bytes"), value: receipt.inputBytes.formatted())
                if let bytes = receipt.outputBytes { LabeledContent(tr("Output bytes"), value: bytes.formatted()) }
                if let status = receipt.httpStatus { LabeledContent("HTTP", value: String(status)) }
                if let retry = receipt.retryMS {
                    LabeledContent(tr("Earliest retry"), value: controlDate(retry).formatted(date: .numeric, time: .standard))
                }
                if let error = receipt.error { InlineIssue(text: controlExplanation(error)) }
                if let usage = receipt.usage {
                    LabeledContent(usage.estimated ? tr("Estimated tokens") : tr("Measured input / output tokens"),
                                   value: usage.inputTokens.formatted() + " / " + usage.outputTokens.formatted())
                    LabeledContent(usage.costEstimated ? tr("Estimated cost") : tr("Reported cost"),
                                   value: controlMoney(usage.costUSD))
                }
                if receipt.holdsTokenReservation {
                    LabeledContent(tr("Reserved tokens"), value: receipt.reservedTokens.formatted())
                    LabeledContent(tr("Cost against budget"), value: controlMoney(receipt.budgetCostUSD))
                }
                identifier(tr("Operation ID"), receipt.id.uuidString)
                identifier(tr("Request fingerprint"), receipt.fingerprint)
                if let result = receipt.resultDigest { identifier(tr("Result fingerprint"), result) }
            }.padding(.top, 8)
        } label: {
            HStack {
                Text(verbatim: step + " · " + receipt.name).lineLimit(2)
                Spacer()
                Text(receipt.state.controlTitle).foregroundStyle(.secondary)
            }
        }
    }
}
