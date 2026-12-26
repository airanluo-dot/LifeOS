import LifeAgent
import LifeCore
import SwiftUI

/// The current selection is unaffected by this one-finding proposal.
struct FindingPanel: View {
    let workspace: Workspace
    let session: OpenLibrary
    let finding: Reference
    @State private var review: FindingReview?
    @State private var choices: [Reference: Reference] = [:]
    @State private var issue: String?
    @State private var preparing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text(tr("Sources for This Finding")).font(.headline)
            if let review {
                ForEach(review.plan.sources, id: \.saved) { source in
                    candidateList(source, review: review)
                    Divider()
                }
                Button(tr("Review Historical Evidence…")) {
                    workspace.requestReview(review.plan.historicalInputs)
                }
                if review.plan.sources.contains(where: { $0.status != .exact }) {
                    Button(tr("Review Confirmed Evidence…")) { Task { await prepare(review) } }
                        .disabled(preparing || !confirmed(review))
                    Text(tr("Check each changed location. Only this finding and its confirmed sources will enter a new approval request."))
                        .foregroundStyle(.secondary).font(.callout)
                }
            } else if issue == nil { ProgressView().controlSize(.small) }
            if let issue { InlineIssue(text: issue) }
        }
        .task(id: session.generation) {
            review = nil
            issue = nil
            choices = [:]
            do {
                let plan = try await FindingReview.load(finding, from: session.store)
                if !Task.isCancelled { review = plan }
            } catch is CancellationError { }
            catch { issue = userMessage(error) }
        }
    }

    @ViewBuilder private func candidateList(_ source: FindingRecheck.Source, review: FindingReview) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(tr("Saved version")).font(.callout).foregroundStyle(.secondary)
            excerpt(source.saved, in: review)
            if source.status != .exact {
                Text(source.status.title).font(.callout).foregroundStyle(.secondary)
                ForEach(source.candidates, id: \.self) { option in
                    HStack(alignment: .top) {
                        Toggle(tr("Confirm this location"), isOn: Binding(
                            get: { choices[source.saved] == option },
                            set: { checked in choices[source.saved] = checked ? option : nil }
                        )).labelsHidden().toggleStyle(.checkbox)
                        excerpt(option, in: review)
                    }
                }
            }
        }
    }

    private func excerpt(_ ref: Reference, in review: FindingReview) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Button {
                workspace.open(ref, reason: tr("Citation"))
            } label: {
                Label(review.locations[ref] ?? tr("Open"), systemImage: "arrow.up.forward")
                    .multilineTextAlignment(.leading)
            }.buttonStyle(.link).contextMenu { ReferenceActions(workspace: workspace, ref: ref) }
            if let item = review.excerpts[ref] {
                Text(verbatim: item.text).textSelection(.enabled)
            }
        }
    }

    private func confirmed(_ review: FindingReview) -> Bool {
        review.plan.sources.allSatisfy { $0.status == .exact || choices[$0.saved] != nil }
    }

    private func prepare(_ preview: FindingReview) async {
        guard !preparing else { return }
        preparing = true
        issue = nil
        defer { preparing = false }
        do {
            let inputs = try await preview.currentInputs(decisions: choices)
            guard workspace.focus == finding, workspace.session === session else { throw WorkspaceError.stale }
            workspace.requestReview(inputs)
        } catch { issue = userMessage(error) }
    }
}
