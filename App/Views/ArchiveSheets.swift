import LifeCore
import SwiftUI

struct ExportSheet: View {
    let workspace: Workspace
    let encrypted: Bool
    @State private var password = ""
    @State private var confirmation = ""
    @State private var selectedOnly = false
    @State private var explicitDependencies = Set<UUID>()
    @State private var preview: ExportPreview?
    @State private var issue: String?
    @State private var acknowledged = false

    private var objects: Set<UUID> {
        Set(workspace.selection.map(\.object)).union(explicitDependencies)
    }
    private var hasFragments: Bool { workspace.selection.contains { $0.fragment != nil } }

    private var ready: Bool {
        guard acknowledged else { return false }
        if encrypted {
            return (12...4096).contains(password.utf8.count) && password.utf8.elementsEqual(confirmation.utf8)
        }
        if selectedOnly {
            return !hasFragments && preview?.requested == objects && preview?.missingDependencies.isEmpty == true
        }
        return true
    }

    var body: some View {
        ActionSheetBody(encrypted ? tr("Encrypted Backup") : tr("Export Library"),
                        confirm: tr("Choose Folder…"), enabled: ready, submit: export) {
            if encrypted {
                Text(tr("The backup contains all private items, original files, versions and review records. Keep the password separately. LifeOS does not save it."))
                SecureField(tr("Password"), text: $password)
                SecureField(tr("Confirm password"), text: $confirmation)
                Text(tr("Use a password of 12 to 4096 UTF-8 bytes."))
                    .font(.callout).foregroundStyle(.secondary)
                if !confirmation.isEmpty && !password.utf8.elementsEqual(confirmation.utf8) {
                    InlineIssue(text: tr("The passwords do not match."))
                }
            } else {
                Text(tr("This archive is readable without LifeOS. It is not encrypted. Store it in a private location."))
                Picker(tr("Include"), selection: $selectedOnly) {
                    Text(tr("Entire library")).tag(false)
                    Text(tr("Collected items")).tag(true).disabled(workspace.selection.isEmpty)
                }
                .onChange(of: selectedOnly) { acknowledged = false }
                if selectedOnly {
                    if hasFragments {
                        InlineIssue(text: tr("This selection contains excerpts. Select whole items explicitly to export their full history."))
                    } else {
                        dependencies
                    }
                } else {
                    Label(tr("Includes all private items, originals and historical versions."), systemImage: "lock")
                }
            }
            Toggle(encrypted ? tr("I have kept a copy of the password.") :
                   tr("I understand this includes complete item histories and original files."),
                   isOn: $acknowledged)
        }
        .onDisappear { password = ""; confirmation = "" }
    }

    @ViewBuilder private var dependencies: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let preview {
                Text(fmt("%lld items · %lld versions · %lld originals", preview.requested.count,
                         preview.versions, preview.originals.count))
                if !preview.missingDependencies.isEmpty {
                    Text(tr("Missing dependencies. Add each item explicitly or change the selection."))
                        .font(.callout).foregroundStyle(.secondary)
                    ScrollView {
                        LazyVStack(alignment: .leading) {
                            ForEach(preview.missingDependencies.sorted(by: { $0.uuidString < $1.uuidString }),
                                    id: \.self) { id in
                                if let store = workspace.session?.store {
                                    HStack {
                                        ReferenceRow(workspace: workspace,
                                                     ref: Reference(library: store.id, object: id),
                                                     reason: tr("Required item")).disabled(true)
                                        Button(tr("Include")) {
                                            explicitDependencies.insert(id)
                                            acknowledged = false
                                        }
                                    }
                                }
                            }
                        }
                    }.frame(height: 130)
                }
                if !explicitDependencies.isEmpty {
                    Button(tr("Remove Added Dependencies")) {
                        explicitDependencies = []
                        acknowledged = false
                    }
                }
            } else if let issue { InlineIssue(text: issue) }
            else { ProgressView().controlSize(.small) }
        }
        .task(id: objects) {
            preview = nil
            issue = nil
            do {
                guard let store = workspace.session?.store else { throw WorkspaceError.missingLibrary }
                let result = try await store.previewExport(objects: objects)
                if !Task.isCancelled { preview = result }
            } catch { issue = userMessage(error) }
        }
    }

    private func export() async throws {
        guard ready, let store = workspace.session?.store else { throw WorkspaceError.stale }
        guard let output = try await FilePanels.archive(store: store,
                                                        objects: selectedOnly ? objects : nil,
                                                        password: encrypted ? password : nil)
        else { throw CancellationError() }
        password = ""
        confirmation = ""
        workspace.notice = Notice(tr("Saved"), output.path)
    }
}

struct RestoreSheet: View {
    let workspace: Workspace
    let source: URL
    let encrypted: Bool
    @State private var password = ""
    @State private var preview: ArchiveSummary?
    @State private var checking = false
    @State private var issue: String?

    var body: some View {
        ActionSheetBody(encrypted ? tr("Restore Encrypted Backup") : tr("Restore from Archive"),
                        confirm: tr("Restore to New Library"), enabled: preview != nil && !checking) {
            guard let preview else { throw WorkspaceError.stale }
            let actual = try await summary()
            guard actual == preview else { throw WorkspaceError.stale }
            try await workspace.restore(from: source, password: encrypted ? password : nil)
            password = ""
        } content: {
            Label(source.lastPathComponent, systemImage: encrypted ? "lock.doc" : "folder")
                .lineLimit(2)
            if encrypted {
                HStack {
                    SecureField(tr("Password"), text: $password)
                        .disabled(checking)
                        .onChange(of: password) { preview = nil; issue = nil }
                    Button(tr("Check Backup")) { Task { await check() } }
                        .disabled(checking || password.isEmpty)
                }
            }
            if checking { ProgressView(tr("Checking archive…")).controlSize(.small) }
            if let issue { InlineIssue(text: issue) }
            if let preview {
                LabeledContent(tr("Versions"), value: preview.versions.formatted())
                LabeledContent(tr("Original files"), value: preview.files.formatted())
                LabeledContent(tr("Original bytes"),
                               value: ByteCountFormatter.string(fromByteCount: preview.bytes, countStyle: .file))
            }
            Text(tr("Later exclusions in accessible local copies will be carried forward. Review changes made on other devices before approving any task."))
                .font(.callout)
            Text(tr("Restoration creates a separate copy. The current library is kept. Credentials and live approvals are not restored."))
                .font(.callout).foregroundStyle(.secondary)
        }
        .task { if !encrypted { await check() } }
        .onDisappear { password = "" }
    }

    private func summary() async throws -> ArchiveSummary {
        if !encrypted { return try await FileAccess.previewArchive(source) }
        let file = source, secret = password
        return try await Task.detached(priority: .userInitiated) {
            try FileAccess.scoped(file) { try Library.previewBackup(from: file, password: secret) }
        }.value
    }

    private func check() async {
        preview = nil
        checking = true
        issue = nil
        defer { checking = false }
        do { preview = try await summary() }
        catch { issue = userMessage(error) }
    }
}
