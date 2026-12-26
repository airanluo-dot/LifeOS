import LifeCore
import SwiftUI

struct WorkspaceSheet: View {
    let workspace: Workspace
    let prompt: Prompt

    @ViewBuilder var body: some View {
        switch prompt.content {
        case let .organize(intent): FolderSheet(workspace: workspace, intent: intent)
        case let .importFiles(batch): ImportSheet(workspace: workspace, batch: batch)
        case let .edit(record, kind): RecordEditor(workspace: workspace, record: record, kind: kind)
        case let .atlasDraft(draft):
            RecordEditor(workspace: workspace, record: nil, kind: draft.kind, draft: draft)
        case let .transcript(record): TranscriptEditor(workspace: workspace, record: record)
        case let .addRegion(record, anchor, quote):
            RegionEditor(workspace: workspace, record: record, anchor: anchor, quote: quote)
        case let .relate(source, target):
            RelationEditor(workspace: workspace, source: source, target: target)
        case let .save(capture): CaptureEditor(workspace: workspace, capture: capture)
        case let .compare(original, latest):
            CompareSheet(workspace: workspace, original: original, latest: latest)
        case let .batch(refs): BatchSheet(workspace: workspace, inputs: refs)
        case let .reminder(refs): ReminderSheet(workspace: workspace, inputs: refs)
        case let .scheduled(request):
            ApprovalSheet(workspace: workspace, inputs: request.inputs, scheduled: request)
        case let .handoff(inputs): ApprovalSheet(workspace: workspace, inputs: inputs)
        case let .compose(sources): CompositionSheet(workspace: workspace, sources: sources)
        case let .migrated(candidates): MigrationChoices(workspace: workspace, candidates: candidates)
        case let .saveQuery(query): SaveQuerySheet(workspace: workspace, search: query)
        case .pasteLink: PasteLinkSheet(workspace: workspace)
        case let .chooseCopy(ref, copies): CopyPicker(workspace: workspace, ref: ref, copies: copies)
        case .extensions: ExtensionsSheet(workspace: workspace)
        case .trash:
            if let session = workspace.session { TrashSheet(workspace: workspace, session: session) }
        case .libraryCheck: LibraryCheckSheet(workspace: workspace)
        case .exportLibrary: ExportSheet(workspace: workspace, encrypted: false)
        case .backup: ExportSheet(workspace: workspace, encrypted: true)
        case let .restoreLibrary(url): RestoreSheet(workspace: workspace, source: url, encrypted: false)
        case let .restoreBackup(url): RestoreSheet(workspace: workspace, source: url, encrypted: true)
        }
    }
}

struct ActionSheetBody<Body: View>: View {
    @Environment(\.dismiss) private var dismiss
    @State private var submitting = false
    @State private var issue: String?
    let title: String
    let confirm: String
    let enabled: Bool
    let width: CGFloat
    let submit: @MainActor () async throws -> Void
    let content: Body

    init(_ title: String, confirm: String = tr("Save"), enabled: Bool = true, width: CGFloat = 530,
         submit: @escaping @MainActor () async throws -> Void, @ViewBuilder content: () -> Body) {
        self.title = title
        self.confirm = confirm
        self.enabled = enabled
        self.width = width
        self.submit = submit
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.title2.bold())
            content.disabled(submitting)
            if let issue { InlineIssue(text: issue) }
            HStack {
                if submitting { ProgressView().controlSize(.small) }
                Spacer()
                Button(tr("Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(submitting)
                Button(confirm) {
                    guard !submitting else { return }
                    issue = nil
                    submitting = true
                    Task { @MainActor in
                        defer { submitting = false }
                        do {
                            try await submit()
                            dismiss()
                        } catch is CancellationError { }
                        catch { issue = userMessage(error) }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!enabled || submitting)
                .accessibilityIdentifier("sheet.confirm")
            }
        }
        .padding(22).frame(width: width)
        .interactiveDismissDisabled(submitting)
    }
}

struct InlineIssue: View {
    let text: String
    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle")
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
    }
}

private struct PasteLinkSheet: View {
    let workspace: Workspace
    @State private var link = ""
    @State private var migrated: [Reference] = []
    @State private var chosen: Reference?

    var body: some View {
        ActionSheetBody(tr("Open LifeOS Link"), confirm: tr("Open"), enabled: !link.isEmpty) {
            guard let url = URL(string: link.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw LibraryError.invalidReference
            }
            let ref = try Reference(url: url)
            if ref.library == workspace.session?.store.id {
                try await workspace.visit(ref, reason: tr("Open link"))
            } else {
                guard let chosen, let store = workspace.session?.store,
                      try await store.migrationCandidates(for: ref).contains(chosen) else {
                    throw LibraryError.wrongLibrary
                }
                try await workspace.visit(chosen, reason: tr("Migrated link"))
            }
        } content: {
            TextField(tr("Paste a LifeOS link"), text: $link)
                .textFieldStyle(.roundedBorder)
                .task(id: link) {
                    migrated = []
                    chosen = nil
                    guard let store = workspace.session?.store,
                          let url = URL(string: link.trimmingCharacters(in: .whitespacesAndNewlines)),
                          let old = try? Reference(url: url), old.library != store.id else { return }
                    let matches = (try? await store.migrationCandidates(for: old)) ?? []
                    if !Task.isCancelled { migrated = matches }
                }
            if !migrated.isEmpty {
                Picker(tr("Confirm a migrated link"), selection: $chosen) {
                    Text(tr("Choose a library copy")).tag(nil as Reference?)
                    ForEach(migrated, id: \.self) { match in
                        Text(verbatim: match.object.uuidString).tag(Optional(match))
                    }
                }
            }
            Text(tr("Links open in the current library. They do not grant access."))
                .font(.callout).foregroundStyle(.secondary)
        }
    }
}

private struct CopyPicker: View {
    @Environment(\.dismiss) private var dismiss
    let workspace: Workspace
    let ref: Reference
    let copies: [UUID]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(tr("Choose a library copy")).font(.title2.bold())
            Text(userMessage(WorkspaceError.ambiguousLibrary)).foregroundStyle(.secondary)
            ForEach(workspace.shelf.locations.filter { copies.contains($0.id) }) { copy in
                Button {
                    dismiss()
                    workspace.reopen(copy.id, following: ref)
                } label: {
                    HStack {
                        Label(copy.name, systemImage: "folder")
                        Spacer()
                        if copy.id == workspace.session?.location.id { Text(tr("Current window")) }
                        Text(String(copy.id.uuidString.prefix(6))).font(.caption.monospaced())
                    }
                }
            }
            HStack {
                Spacer()
                Button(tr("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.padding(22).frame(width: 490)
    }
}
