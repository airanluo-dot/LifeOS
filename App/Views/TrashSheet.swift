import LifeCore
import SwiftUI

struct TrashSheet: View {
    let workspace: Workspace
    let session: OpenLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var items: [Record] = []
    @State private var plan: TrashPlan?
    @State private var issue: String?
    @State private var action: Task<Void, Never>?
    @State private var confirm = false
    @State private var erasing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(tr("Trash")).font(.title2.bold())
            Text(tr("Restoring returns an item to the library. Emptying Trash removes all listed items and their history from this copy."))
                .foregroundStyle(.secondary).font(.callout)
            List(items) { item in
                HStack {
                    Label(item.content.title, systemImage: Kind.symbol(item.kind)).lineLimit(2)
                    Spacer()
                    Button(tr("Restore")) { restore(item) }.buttonStyle(.bordered).controlSize(.small)
                }
            }
            .frame(height: 185)
            .overlay {
                if items.isEmpty && action == nil {
                    ContentUnavailableView(tr("Trash is empty"), systemImage: "trash")
                }
            }
            .disabled(action != nil)
            if let plan {
                Text(fmt("%lld versions · %lld originals", plan.revisions, plan.removableOriginals))
                if plan.sharedOriginals > 0 {
                    Text(fmt("%lld shared originals will remain.", plan.sharedOriginals)).font(.callout)
                }
                if !plan.blockers.isEmpty {
                    InlineIssue(text: tr("Other records still depend on these items. Check their history before removing anything."))
                    ScrollView {
                        VStack(alignment: .leading) {
                            ForEach(plan.blockers.prefix(30), id: \.self) { ref in
                                TrashDependency(workspace: workspace, ref: ref) { dismiss() }
                            }
                            if plan.blockers.count > 30 { Text(fmt("Showing the first %lld issues.", 30)) }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 88)
                }
            }
            if let issue { InlineIssue(text: issue) }
            HStack {
                if let action {
                    ProgressView().controlSize(.small)
                    Button(tr("Cancel")) { action.cancel() }.disabled(erasing)
                } else {
                    Button(tr("Empty Trash…"), role: .destructive) { confirm = true }
                        .disabled(items.isEmpty || plan?.blockers.isEmpty != true || !session.liveRuns.isEmpty)
                    Button(tr("Refresh")) { load() }
                }
                Spacer()
                Button(tr("Done")) { dismiss() }.disabled(action != nil).keyboardShortcut(.cancelAction)
            }
        }
        .frame(width: 515).padding(22)
        .interactiveDismissDisabled(action != nil)
        .confirmationDialog(tr("Permanently erase all items in Trash?"), isPresented: $confirm, titleVisibility: .visible) {
            Button(tr("Erase Permanently"), role: .destructive) { erase() }
            Button(tr("Cancel"), role: .cancel) {}
        } message: {
            Text(tr("This cannot be undone. Backups, exported files, shared originals and other copies are not erased."))
        }
        .onAppear { load() }
        .onDisappear { if !erasing { action?.cancel() } }
    }

    private func load() {
        guard action == nil else { return }
        run { }
    }

    private func restore(_ record: Record) {
        run {
            try await session.store.setTrashed(record.ref, false)
            session.changed()
        }
    }

    private func erase() {
        guard let plan, plan.blockers.isEmpty, session.liveRuns.isEmpty else { return }
        erasing = true
        run {
            try await session.store.emptyTrash(confirming: plan)
            workspace.resetAfterErasure()
            session.changed()
        }
    }

    private func run(_ operation: @escaping @MainActor () async throws -> Void) {
        guard action == nil else { return }
        issue = nil
        plan = nil
        action = Task { @MainActor in
            defer { erasing = false; action = nil }
            do {
                try await operation()
                let result = try await session.store.previewEmptyTrash()
                var rows: [Record] = []
                for ref in result.items {
                    try Task.checkCancellation()
                    rows.append(try await session.store.read(ref))
                }
                items = rows
                plan = result
            } catch is CancellationError { issue = tr("Cancelled") }
            catch { issue = userMessage(error) }
        }
    }
}

private struct TrashDependency: View {
    let workspace: Workspace
    let ref: Reference
    let close: () -> Void
    @State private var label: ReferenceLabel?
    var body: some View {
        Button {
            close()
            workspace.open(ref, reason: tr("Trash"))
        } label: {
            Text(verbatim: label?.title ?? tr("Loading…"))
        }.buttonStyle(.link)
        .task(id: ref) { label = await workspace.label(for: ref) }
    }
}
