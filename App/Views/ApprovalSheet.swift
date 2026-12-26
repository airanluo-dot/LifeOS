import LifeAgent
import LifeCore
import SwiftUI

struct ApprovalSheet: View {
    @Environment(\.dismiss) private var dismiss
    let workspace: Workspace
    let inputs: [Reference]
    var scheduled: ReviewTicket? = nil
    @State private var provider = ReviewProvider.sources
    @State private var read = false
    @State private var draft = false
    @State private var reviewedRestoration = false
    private var needsReview: Bool { workspace.session?.store.isRecovered == true && !reviewedRestoration }
    @State private var issue: String?
    @State private var resolving = false

    private var review: ReviewSession { workspace.review }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(tr("Review Evidence")).font(.title2.bold())
            if let ticket = review.ticket {
                approvedScope(ticket)
            } else {
                Text(tr("Compare the selected evidence with each claim and create a cited draft."))
                Picker(tr("Method"), selection: $provider) {
                    ForEach(ReviewProvider.allCases) { method in
                        Text(method.title).tag(method)
                    }
                }.disabled(review.isActive || scheduled != nil)
                Text(tr("Only the exact text shown in the next step can be used. There is no network or automatic model switch."))
                    .font(.callout).foregroundStyle(.secondary)
                ScrollView {
                    LazyVStack(alignment: .leading) {
                        ForEach(Array(inputs.enumerated()), id: \.offset) { index, ref in
                            ReferenceRow(workspace: workspace, ref: ref, reason: tr("Selection"), index: index)
                                .disabled(true)
                        }
                    }
                }.frame(height: 180)
            }
            if let issue { InlineIssue(text: issue) }
            footer
        }
        .padding(22).frame(width: 555)
        .interactiveDismissDisabled(review.isActive)
        .onDisappear {
            if review.phase == .awaiting || review.phase == .preparing {
                let engine = review
                Task { try? await engine.revoke() }
            }
        }
    }

    private func approvedScope(_ ticket: ReviewTicket) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            Label(ticket.modelName, systemImage: "desktopcomputer").font(.headline)
            Text(fmt("%lld of %lld input bytes · Expires %@", review.inputBytes, ticket.maxBytes,
                     ticket.expires.formatted(date: .omitted, time: .standard)))
                .font(.callout).foregroundStyle(.secondary)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(Array(review.excerpts.enumerated()), id: \.offset) { index, item in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: "[\(index + 1)] \(Kind.name(item.kind))")
                                .font(.callout.weight(.medium)).foregroundStyle(.secondary)
                            Text(verbatim: item.text)
                                .accessibilityIdentifier("approval.input.\(index)")
                                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }.padding(12)
            }
            .frame(height: 202)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            if workspace.session?.store.isRecovered == true {
                Toggle(tr("I checked these restored items for later withdrawals and exclusions."), isOn: $reviewedRestoration)
            }
            Toggle(tr("Read only the text shown above"), isOn: $read)
                .accessibilityIdentifier("approval.read")
            Toggle(tr("Save one local review and its cited draft"), isOn: $draft)
                .accessibilityIdentifier("approval.write")
            Label(tr("Sending, original media and further exploration are denied."), systemImage: "lock")
                .font(.callout).foregroundStyle(.secondary)
        }
        .disabled(review.phase != .awaiting)
    }

    private var footer: some View {
        HStack {
            if [.preparing, .running, .stopping].contains(review.phase) {
                ProgressView().controlSize(.small)
                Text(review.phase == .running ? tr("Comparing evidence…") : tr("Updating request…"))
                    .font(.callout)
            }
            Spacer()
            Button(cancelLabel) { Task { await decline() } }
                .disabled(resolving || review.phase == .stopping)
                .keyboardShortcut(.cancelAction)
            if review.phase == .awaiting {
                Button(tr("Approve Once")) { Task { await approve() } }
                    .disabled(!read || !draft || resolving || needsReview)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("approval.confirm")
            } else if review.phase == .idle {
                Button(tr("Preview Request")) { Task { await prepare() } }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("approval.preview")
            }
        }
    }

    private var cancelLabel: String {
        switch review.phase {
        case .running, .stopping: tr("Revoke and Stop")
        case .awaiting: tr("Decline")
        default: tr("Cancel")
        }
    }

    private func prepare() async {
        guard let session = workspace.session, !review.isActive else { return }
        read = false
        reviewedRestoration = false
        draft = false
        issue = nil
        do { try await review.prepare(inputs, in: session, using: provider, request: scheduled) }
        catch is CancellationError { }
        catch { issue = userMessage(error) }
    }

    private func approve() async {
        guard !resolving, !needsReview, review.phase == .awaiting else { return }
        issue = nil
        do {
            let output = try await review.approve(read: read, draft: draft)
            try await workspace.visit(output.artifact.ref, reason: tr("Review Evidence"), as: .reports)
            dismiss()
        } catch ReviewError.revoked { dismiss() }
        catch { issue = userMessage(error) }
    }

    private func decline() async {
        resolving = true
        defer { resolving = false }
        do {
            if review.isActive { try await review.revoke() }
            dismiss()
        } catch { issue = userMessage(error) }
    }
}

struct RunSummary: View {
    let workspace: Workspace
    let session: OpenLibrary
    let record: Record

    private var fields: [String: String] { record.content.fields }
    private var state: RunState? { fields["state"].flatMap(RunState.init(rawValue:)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            LabeledContent(tr("State"), value: state?.title ?? tr("Unknown"))
            if let parent = fields["parentID"].flatMap(UUID.init(uuidString:)) {
                Button(tr("Open Review Group")) {
                    workspace.open(Reference(library: record.library, object: parent), reason: tr("Review group"))
                }
            }
            if let request = session.reminder.pending, request.id == record.id {
                Button(tr("Review Request…")) { workspace.prompt = Prompt(.scheduled(request)) }
            }
            if let model = fields["model"] { LabeledContent(tr("Method"), value: model) }
            if let budget = fields["maxBytes"] { LabeledContent(tr("Input byte limit"), value: budget) }
            if let actual = fields["bytes"] { LabeledContent(tr("Input bytes used"), value: actual) }
            LabeledContent(tr("External calls"), value: fields["externalCalls"] ?? tr("Unknown"))
            if fields["send"] == "denied" {
                Label(tr("Sending denied"), systemImage: "lock")
            }
            if let code = fields["error"], let problem = ReviewError(rawValue: code) {
                InlineIssue(text: userMessage(problem))
            }
            if let state, !state.isTerminal, state != .paused, !session.liveRuns.contains(record.id),
               fields["task"] == "lifeos.local-review.v1" {
                Button(tr("Pause Interrupted Run")) {
                    workspace.run(tr("Updating request…")) { workspace in
                        let engine = ReviewEngine(library: session.store)
                        let paused = try await engine.pauseInterrupted(record.ref)
                        session.changed()
                        try await workspace.visit(paused.ref, reason: tr("Pause Interrupted Run"))
                    }
                }
            }
            if let count = fields["inputCount"].flatMap(Int.init), count > 0, count <= record.content.links.count {
                Button(tr("New Review with These Inputs…")) {
                    workspace.requestReview(Array(record.content.links.prefix(count)))
                }
            }
            Text(tr("A new run always requires a new approval.")).font(.callout).foregroundStyle(.secondary)
        }
    }
}
