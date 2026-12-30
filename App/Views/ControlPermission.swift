import LifeAgent
import LifeCore
import SwiftUI

/// All labels are derived from the frozen proposal. The sheet never re-reads a
/// newer Agent, changes the model, or edits an outbound request during review.
struct ControlScope {
    let ticket: ControlTicket?
    let local: LocalSchedulePreview?
    let graph: SavedWorkflow
    let agents: [SavedAgent]
    let tools: [ToolDefinition]
    let excerpts: [Excerpt]
    let assignments: [UUID: [Reference]]
    let required: Set<ToolGrant>
    let offered: Set<ToolGrant>
    let recovered: Bool
    let expires: Date

    init(_ request: ControlTicket) {
        ticket = request
        local = nil
        graph = request.workflow
        agents = request.agents
        tools = request.tools
        excerpts = request.excerpts
        assignments = request.assignments
        required = request.requiredTools
        offered = request.offeredTools
        recovered = request.recovered
        expires = request.expires
    }

    init(_ preview: LocalSchedulePreview) {
        ticket = nil
        local = preview
        graph = preview.workflow
        agents = preview.agents
        tools = preview.tools
        excerpts = preview.excerpts
        assignments = preview.assignments
        required = preview.requiredTools
        offered = preview.offeredTools
        recovered = preview.recovered
        expires = preview.expires
    }
}

struct ControlPermission: View {
    let nav: ControlNavigator
    let scope: ControlScope
    @Environment(\.dismiss) private var dismiss
    @State private var approval = ControlApproval()
    @State private var submitted = false
    @State private var busy = false
    @State private var issue: String?
    @State private var repeats = 1
    @State private var minutes = 60

    private var gate: WorkflowNode? { scope.ticket?.gate }

    private var valid: Bool {
        approval.read && approval.write && scope.required.isSubset(of: approval.tools) &&
        (scope.ticket?.usesLoopback != true || approval.loopback) &&
        (scope.ticket?.usesRemote != true || approval.requestRemoteApproval) &&
        (!scope.recovered || approval.confirmedRecovery) && gate?.id == approval.gate
    }

    var body: some View {
        ControlPanel(scope.local == nil ? tr("Review Run") : tr("Automatic Local Runs"), issue: issue, busy: busy) {
            ControlHeading(title: scope.graph.value.name, symbol: "lock.shield",
                           caption: fmt("Review expires at %@", scope.expires.formatted(date: .omitted, time: .standard)))
            if let gate { human(gate) }
            if let rule = scope.local { recurring(rule) }
            Divider()
            grants
            Divider()
            ControlBlock(title: tr("Run budget"), icon: "gauge.with.dots.needle.50percent") {
                ControlBudgetView(budget: scope.graph.value.budget, spend: scope.ticket?.run.value.spend)
            }
            Divider()
            ControlBlock(title: tr("Approved text and source versions"), icon: "text.quote") {
                ForEach(Array(scope.excerpts.enumerated()), id: \.element.ref) { index, excerpt in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(fmt("Input %lld", index + 1)).font(.subheadline.weight(.medium))
                        ControlInputLabel(library: nav.host.library, ref: excerpt.ref)
                        Text(verbatim: excerpt.text).textSelection(.enabled)
                    }
                    Divider()
                }
            }
            if let ticket = scope.ticket, !ticket.priorOutputs.isEmpty {
                DisclosureGroup(tr("Previous outputs available to connected steps")) {
                    ForEach(ticket.priorOutputs, id: \.ref) { item in
                        Text(verbatim: item.text).textSelection(.enabled)
                        Divider()
                    }
                }
            }
            definitions
        } actions: {
            if scope.ticket != nil {
                Button(tr("Decline Run"), role: .destructive) { decline() }
                    .accessibilityIdentifier("control.declineRun")
            }
            Spacer()
            Button(tr("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
            TimelineView(.periodic(from: .now, by: 1)) { clock in
                Button(scope.ticket == nil ? tr("Enable Local Runs") : tr("Approve and Run")) { submit() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!valid || scope.expires <= clock.date)
                    .accessibilityIdentifier("control.start")
            }.fixedSize()
        }
        .onDisappear {
            guard !submitted, let ticket = scope.ticket else { return }
            Task { await nav.host.scheduler.discard(ticket) }
        }
    }

    @ViewBuilder private var grants: some View {
        ControlBlock(title: tr("Permissions for this review"), icon: "hand.raised") {
            Toggle(tr("Read only the displayed sources and approved mapped data."), isOn: $approval.read)
                .accessibilityIdentifier("control.grantRead")
            Toggle(tr("Write step results, receipts and outputs to this library."), isOn: $approval.write)
                .accessibilityIdentifier("control.grantWrite")
            ForEach(scope.agents) { agent in
                let selected = scope.offered.filter { $0.agent == agent.id }.sorted { $0.tool < $1.tool }
                ForEach(selected, id: \.self) { grant in
                    if let definition = scope.tools.first(where: { $0.id == grant.tool }) {
                        Toggle(isOn: binding(grant)) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: agent.value.name + " · " + definition.controlTitle)
                                Text(verbatim: grant.tool + " · v" + String(definition.version) + " · " +
                                     (scope.required.contains(grant) ? tr("Required") : tr("Optional")))
                                    .font(.caption.monospaced()).foregroundStyle(.secondary)
                                Text(verbatim: definition.controlSummary).font(.callout).foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityIdentifier("control.grant." + grant.tool)
                    }
                }
            }
            if scope.ticket?.usesLoopback == true {
                Toggle(tr("Allow review of requests to the local model service."), isOn: $approval.loopback)
                    .accessibilityIdentifier("control.grantLocal")
            }
            if scope.ticket?.usesRemote == true {
                Toggle(tr("Ask before each external delivery. Nothing is sent by this approval alone."),
                       isOn: $approval.requestRemoteApproval)
                    .accessibilityIdentifier("control.grantRemote")
            }
            if scope.recovered {
                Toggle(tr("I verified this restored copy and its current restrictions."), isOn: $approval.confirmedRecovery)
                    .accessibilityIdentifier("control.grantRecovered")
            }
        }
    }

    private func binding(_ grant: ToolGrant) -> Binding<Bool> {
        Binding(get: { approval.tools.contains(grant) }, set: { value in
            if value { approval.tools.insert(grant) } else { approval.tools.remove(grant) }
        })
    }

    private func human(_ node: WorkflowNode) -> some View {
        ControlBlock(title: node.name, icon: "person.fill.questionmark") {
            if !node.instruction.isEmpty { Text(verbatim: node.instruction) }
            if let ticket = scope.ticket {
                ForEach(Array(ticket.gateValues.enumerated()), id: \.offset) { index, value in
                    Text(verbatim: value).textSelection(.enabled)
                        .accessibilityIdentifier("control.gateValue.\(index)")
                }
            }
            Toggle(tr("Approve the displayed decision for this pass only."), isOn: Binding(
                get: { approval.gate == node.id },
                set: { approval.gate = $0 ? node.id : nil }
            )).accessibilityIdentifier("control.grantDecision")
        }
    }

    private func recurring(_ review: LocalSchedulePreview) -> some View {
        ControlBlock(title: review.schedule.value.name, icon: "clock") {
            Text(tr("Only these fixed inputs and local settings may repeat. Each run has the displayed budget. A human gate, interruption or failure stops automatic execution."))
            Stepper(fmt("Maximum runs %lld", repeats), value: $repeats, in: 1...100)
            Stepper(fmt("Permission lasts %lld minutes", minutes), value: $minutes, in: 1...1_440)
        }
    }

    @ViewBuilder private var definitions: some View {
        ControlBlock(title: tr("Models, tasks and data flow"), icon: "arrow.triangle.branch") {
            ForEach(scope.agents) { item in
                VStack(alignment: .leading, spacing: 7) {
                    Text(verbatim: item.value.name).font(.headline)
                    ControlAgentSummary(agent: item.value)
                }
                Divider()
            }
            ForEach(scope.graph.value.nodes) { node in
                let indices = (scope.assignments[node.id] ?? []).compactMap { ref in
                    scope.excerpts.firstIndex { $0.ref == ref }.map { String($0 + 1) }
                }
                ControlStepPlan(node: node, graph: scope.graph.value,
                                agents: scope.agents.map(\.value), assigned: indices)
            }
        }
    }

    private func submit() {
        guard valid, scope.expires > Date() else { issue = controlMessage(ControlFailure.expired); return }
        if let ticket = scope.ticket {
            submitted = true
            nav.select(.runs, ticket.run.id)
            nav.host.submit(ticket, approval: approval)
            dismiss()
        } else if let local = scope.local {
            busy = true
            Task {
                defer { busy = false }
                do {
                    guard !nav.host.suspended else { throw ControlFailure.revoked }
                    try await nav.host.schedules.armLocal(local, approval: approval, repetitions: repeats,
                                                         validFor: TimeInterval(minutes * 60))
                    await nav.host.refresh()
                    dismiss()
                } catch { issue = controlMessage(error) }
            }
        }
    }

    private func decline() {
        guard let ticket = scope.ticket else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let saved = try await nav.host.scheduler.decline(ticket)
                submitted = true
                await nav.changed(.runs, id: saved.id)
                dismiss()
            } catch { issue = controlMessage(error) }
        }
    }
}

struct ControlDelivery: View {
    let nav: ControlNavigator
    let item: DeliveryPreview
    @Environment(\.dismiss) private var dismiss
    @State private var consent = ControlDeliveryConsent()

    private var open: Bool {
        nav.host.deliveries.contains { $0.id == item.id && $0.fingerprint == item.fingerprint }
    }

    var body: some View {
        let request = item.request
        ControlPanel(request.profile.isRemote ? tr("Confirm External Delivery") : tr("Confirm Local Model Request")) {
            ControlHeading(title: item.node.name, symbol: "arrow.up.right.square",
                           caption: request.profile.provider.agentTitle + " · " + request.profile.model)
            Text(verbatim: request.destination?.absoluteString ?? "").font(.headline.monospaced()).textSelection(.enabled)
                .accessibilityIdentifier("control.deliveryDestination")
            LabeledContent(tr("Maximum tokens"), value: request.maximumTokens.formatted())
            LabeledContent(tr("Estimated maximum cost"), value: controlMoney(request.maximumCostUSD))
            LabeledContent(tr("Review expires"), value: item.expires.formatted(date: .numeric, time: .standard))
            Text(verbatim: item.fingerprint).font(.caption.monospaced()).textSelection(.enabled)
            Divider()
            Text(tr("Exact request body")).font(.headline)
            Text(tr("The service receives this body and, if configured, its Keychain credential in a separate header."))
                .font(.callout).foregroundStyle(.secondary)
            Text(verbatim: String(decoding: request.payload, as: UTF8.self)).font(.callout.monospaced())
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("control.deliveryBody")
        } actions: {
            // Keep the deliberate per-request consent with the fixed footer.
            // A long synthesized body can scroll below the visible document
            // viewport; the checkbox must never sit behind the action buttons.
            VStack(alignment: .leading, spacing: 12) {
                Toggle(tr("I checked the destination, body and price for this one request."), isOn: Binding(
                    get: { consent.matches(item) }, set: { consent.set($0, for: item) }))
                    .accessibilityIdentifier("control.allowDelivery")
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 12) {
                    Button(tr("Decline and Stop"), role: .destructive) {
                        consent.set(false, for: item)
                        nav.host.respond(to: item, send: false)
                        dismiss()
                    }.accessibilityIdentifier("control.denyDelivery")
                    Spacer()
                    Button(tr("Review Later")) {
                        consent.set(false, for: item)
                        dismiss()
                    }.keyboardShortcut(.cancelAction)
                    TimelineView(.periodic(from: .now, by: 1)) { clock in
                        Button(tr("Send Once")) {
                            guard open, consent.consume(item) else { return }
                            nav.host.respond(to: item, send: true)
                            dismiss()
                        }.buttonStyle(.borderedProminent)
                            .disabled(!consent.matches(item) || !open || item.expires <= clock.date)
                            .accessibilityIdentifier("control.sendOnce")
                    }.fixedSize()
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.onChange(of: open) { if !open { dismiss() } }
    }
}
