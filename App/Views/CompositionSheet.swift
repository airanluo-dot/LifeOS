import AppKit
import LifeCore
import SwiftUI

extension Workspace {
    func chooseArchives() {
        guard canSwitch else { return }
        let panel = NSOpenPanel()
        panel.message = tr("Choose one full archive to fork, or several to combine.")
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.treatsFilePackagesAsDirectories = true
        panel.canCreateDirectories = false
        Task {
            guard await panel.begin() == .OK, canSwitch, !panel.urls.isEmpty else { return }
            prompt = Prompt(.compose(panel.urls))
        }
    }


}

struct CompositionSheet: View {
    let workspace: Workspace
    let sources: [URL]
    @State private var summaries: [ArchiveSummary] = []
    @State private var issue: String?
    @State private var accepted = false
    @State private var name = ""
    private var title: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        ActionSheetBody(tr("Fork or Combine Libraries"), confirm: tr("Create New Library"),
                        enabled: accepted && !title.isEmpty && summaries.count == sources.count) {
            guard try await inspect() == summaries else { throw WorkspaceError.stale }
            let combined = try await workspace.shelf.create(name: title, composing: sources)
            workspace.activate(combined)
        } content: {
            TextField(tr("Library name"), text: $name).textFieldStyle(.roundedBorder)
            Text(tr("Sources stay untouched. A new library keeps both histories even if names or IDs match. Old links require confirmation."))
                .font(.callout)
            if let issue { InlineIssue(text: issue) }
            else if summaries.isEmpty { ProgressView(tr("Checking archive…")) }
            else {
                List(Array(sources.enumerated()), id: \.offset) { index, source in
                    let summary = summaries[index]
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: source.lastPathComponent)
                        Text(fmt("%lld versions · %lld originals", summary.versions, summary.files))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.frame(height: 145)
                Toggle(tr("Include all private items and their history in the new library."), isOn: $accepted)
            }
        }
        .task {
            do { summaries = try await inspect() }
            catch { issue = userMessage(error) }
        }
    }

    private func inspect() async throws -> [ArchiveSummary] {
        var result: [ArchiveSummary] = []
        for source in sources {
            let summary = try await FileAccess.previewArchive(source)
            guard summary.versions <= 100_000 else { throw LibraryError.tooLarge }
            guard !summary.partial else { throw LibraryError.invalidCommand }
            result.append(summary)
        }
        return result
    }
}

struct MigrationChoices: View {
    @Environment(\.dismiss) private var dismiss
    let workspace: Workspace
    let candidates: [Reference]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(tr("Confirm a migrated link")).font(.title2.bold())
            Text(tr("The link belongs to a different library. Choose a verified location in this copy."))
                .foregroundStyle(.secondary)
            List(candidates, id: \.self) { ref in
                MigrationRow(workspace: workspace, ref: ref) { dismiss() }
            }.frame(height: 190)
            Button(tr("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
        }.padding(22).frame(width: 480)
    }
}

private struct MigrationRow: View {
    let workspace: Workspace
    let ref: Reference
    let close: () -> Void
    @State private var label: ReferenceLabel?
    var body: some View {
        Button {
            close()
            workspace.open(ref, reason: tr("Migrated link"))
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: label?.title ?? tr("Loading…"))
                Text(verbatim: (label?.subtitle ?? "") + " · " + String(ref.object.uuidString.prefix(8)))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
        .task(id: ref) { label = await workspace.label(for: ref) }
    }
}
