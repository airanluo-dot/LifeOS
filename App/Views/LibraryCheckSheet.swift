import LifeCore
import SwiftUI

struct LibraryCheckSheet: View {
    @Environment(\.dismiss) private var dismiss
    let workspace: Workspace
    @State private var report: LibraryCheck?
    @State private var action: Task<Void, Never>?
    @State private var issue: String?
    @State private var recovery: URL?
    @State private var repairing = false
    @State private var approved = false

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text(tr("Library Check")).font(.title2.bold())
            Text(tr("Checks records, links, originals and indexes. A check alone makes no changes."))
                .font(.callout).foregroundStyle(.secondary)
            if let report {
                LabeledContent(tr("Versions"), value: report.revisions.formatted())
                LabeledContent(tr("Original files"), value: report.originals.formatted())
                LabeledContent(tr("Issues"), value: report.issueCount.formatted())
                if report.issueCount > 0 {
                    issueList(report)
                } else {
                    Label(tr("No issues found."), systemImage: "checkmark.circle")
                }
                if let recovery {
                    Text(fmt("Recovery copy · %@", recovery.lastPathComponent))
                        .font(.callout).foregroundStyle(.secondary)
                }
                if report.nonIndexIssues == 0 {
                    Divider()
                    Toggle(tr("Save an unencrypted recovery copy of the full library before rebuilding indexes."),
                           isOn: $approved).disabled(action != nil)
                    Button(tr("Rebuild Search and Links")) { start(repair: true) }
                        .disabled(!approved || action != nil)
                } else {
                    InlineIssue(text: tr("Original records need attention. Automatic index repair is unavailable."))
                }
            }
            if let issue { InlineIssue(text: issue) }
            HStack {
                if let action {
                    ProgressView(repairing ? tr("Rebuilding indexes…") : tr("Checking library…"))
                        .controlSize(.small)
                    Spacer()
                    Button(tr("Cancel")) { action.cancel() }.keyboardShortcut(.cancelAction)
                } else {
                    Button(tr("Check Again")) { start(repair: false) }
                    Spacer()
                    Button(tr("Done")) { dismiss() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(22).frame(width: 500)
        .interactiveDismissDisabled(action != nil)
        .onAppear { start(repair: false) }
        .onDisappear { action?.cancel() }
    }

    private func issueList(_ report: LibraryCheck) -> some View {
        DisclosureGroup(tr("Diagnostic details")) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(report.issues.enumerated()), id: \.offset) { _, item in
                        Text(verbatim: [item.code, item.revision?.uuidString].compactMap { $0 }.joined(separator: " · "))
                            .textSelection(.enabled).font(.caption.monospaced())
                    }
                    if report.issueCount > report.issues.count {
                        Text(fmt("Showing the first %lld issues.", report.issues.count))
                    }
                }
            }.frame(maxHeight: 140)
        }
    }

    private func start(repair: Bool) {
        guard action == nil, let session = workspace.session else { return }
        issue = nil
        repairing = repair
        action = Task { @MainActor in
            defer { action = nil; approved = false }
            do {
                if repair {
                    guard approved, report?.nonIndexIssues == 0,
                          let parent = await FilePanels.folder(tr("Choose a private folder for the recovery copy."))
                    else { return }
                    let started = parent.startAccessingSecurityScopedResource()
                    defer { if started { parent.stopAccessingSecurityScopedResource() } }
                    let destination = parent.appendingPathComponent("LifeOS-Recovery-\(UUID())", isDirectory: true)
                    report = try await session.store.repairIndexes(recoveryPoint: destination)
                    recovery = destination
                    session.changed()
                } else {
                    report = try await session.store.check()
                }
            } catch is CancellationError { issue = tr("Cancelled") }
            catch { issue = userMessage(error) }
        }
    }
}
