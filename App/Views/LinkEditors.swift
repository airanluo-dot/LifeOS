import LifeCore
import SwiftUI

struct CaptureEditor: View {
    let workspace: Workspace
    let capture: Capture
    @State private var title = ""
    @State private var note = ""

    var body: some View {
        ActionSheetBody(capture.title, enabled: !capture.links.isEmpty &&
                        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
            try await workspace.save(capture, title: title, note: note)
        } content: {
            TextField(tr("Title"), text: $title)
            TextField(tr("Add a note"), text: $note, axis: .vertical).lineLimit(1...4)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(capture.links.enumerated()), id: \.offset) { index, ref in
                        if capture.type == .trail, capture.visits.indices.contains(index) {
                            Text(capture.visits[index].reason).font(.caption).foregroundStyle(.secondary)
                        }
                        ReferenceRow(workspace: workspace, ref: ref, reason: capture.title, index: index)
                            .disabled(true)
                    }
                }
            }.frame(maxHeight: capture.type == .bookmark ? 76 : 205)
            Text(tr("Saved references stay pinned to these versions. This does not give an agent access."))
                .font(.callout).foregroundStyle(.secondary)
        }
        .task {
            guard let first = capture.links.first else { return }
            let source = await workspace.label(for: first)
            guard title.isEmpty else { return }
            title = switch capture.type {
            case .bookmark: String(source.title.prefix(80))
            case .selection: fmt("Selection · %lld", capture.links.count)
            case .trail: fmt("Trail from %@", String(source.title.prefix(48)))
            }
        }
    }
}

struct RelationEditor: View {
    let workspace: Workspace
    let source: Reference
    @State private var target: Reference?
    @State private var query = ""
    @State private var kind = "cites"
    @State private var note = ""
    @State private var candidates: [BrowserRow] = []
    @State private var sourceLabel: ReferenceLabel?
    @State private var searching = false
    @State private var issue: String?
    @State private var next: Int?

    init(workspace: Workspace, source: Reference, target: Reference?) {
        self.workspace = workspace
        self.source = source
        _target = State(initialValue: target)
    }

    var body: some View {
        ActionSheetBody(tr("Add Relation"), enabled: target != nil && target != source) {
            guard let target else { throw LibraryError.invalidLink }
            try await workspace.relate(source, to: target, type: kind, note: note)
        } content: {
            Label(sourceLabel?.title ?? tr("Loading…"), systemImage: sourceLabel?.symbol ?? "link")
                .lineLimit(2)
            Picker(tr("Relation"), selection: $kind) {
                ForEach(["cites", "supports", "contradicts", "dependsOn", "supersedes", "context", "mentions"],
                        id: \.self) { type in
                    Text(Kind.predicate(type)).tag(type)
                }
            }
            TextField(tr("Find a target or excerpt"), text: $query).textFieldStyle(.roundedBorder)
            List(selection: $target) {
                ForEach(candidates) { item in
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: Kind.symbol(item.kind))
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: item.title).lineLimit(1)
                            if let location = item.location { Text(location).font(.caption.monospacedDigit()) }
                            if !item.snippet.isEmpty {
                                Text(verbatim: item.snippet).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                    }.tag(item.id)
                }
                if let offset = next, !searching {
                    Button(tr("Load more")) { Task { await find(query, offset: offset) } }
                }
                if searching { ProgressView().controlSize(.small) }
            }
            .frame(height: 190).listStyle(.inset)
            if let target {
                ReferenceRow(workspace: workspace, ref: target, reason: tr("End of relation")).disabled(true)
            }
            if let issue { InlineIssue(text: issue) }
            TextField(tr("Why are these connected?"), text: $note, axis: .vertical).lineLimit(1...3)
            Text(tr("This records a directed relation. Verification remains separate."))
                .foregroundStyle(.secondary).font(.callout)
        }
        .task { sourceLabel = await workspace.label(for: source) }
        .task(id: query) { await find(query) }
    }

    private func find(_ text: String, offset: Int = 0) async {
        guard let store = workspace.session?.store else { return }
        searching = true
        issue = nil
        defer { if text == query { searching = false } }
        do {
            if !text.isEmpty { try await Task.sleep(for: .milliseconds(120)) }
            var state = WindowContext()
            state.search = text
            let fetched = try await BrowserQuery(state, generation: 0).page(from: store, offset: offset)
            var rows = offset == 0 ? [] : candidates
            if offset == 0 && text.isEmpty {
                for ref in workspace.selection {
                    if let record = try? await store.read(ref) {
                        rows.append(BrowserRow(record, ref: ref))
                    }
                }
            }
            var seen: Set<Reference> = [source]
            try Task.checkCancellation()
            guard text == query else { return }
            candidates = (rows + fetched.rows).filter { seen.insert($0.id).inserted }
            next = fetched.next
        } catch is CancellationError { }
        catch { issue = userMessage(error) }
    }
}

struct CompareSheet: View {
    @Environment(\.dismiss) private var dismiss
    let workspace: Workspace
    let original: Record
    let latest: Record
    @State private var confirm = false
    @State private var issue: String?
    @State private var saving = false

    private var restorable: Bool {
        original.revision != latest.revision && latest.content.fields["locked"] != "true"
            && !["run", "review", "artifact"].contains(original.kind)
            && original.content.fields["memory"] == latest.content.fields["memory"]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text(tr("Compare Versions")).font(.title2.bold())
            HStack(alignment: .top, spacing: 16) {
                version(original, other: latest, title: tr("Saved version"))
                Divider()
                version(latest, other: original, title: tr("Latest version"))
            }.frame(height: 360)
            if let issue { InlineIssue(text: issue) }
            HStack {
                if restorable {
                    Button(tr("Restore Saved Version…")) { confirm = true }
                        .disabled(saving)
                }
                Spacer()
                Button(tr("Done")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(22).frame(width: 690)
        .confirmationDialog(tr("Create a new revision from this saved version?"), isPresented: $confirm) {
            Button(tr("Restore version")) {
                saving = true
                Task {
                    defer { saving = false }
                    do {
                        try await workspace.restoreVersion(original, replacing: latest)
                        dismiss()
                    } catch { issue = userMessage(error) }
                }
            }
        }
    }

    private func version(_ item: Record, other: Record, title: String) -> some View {
        let changed = item.content.text != other.content.text
        return ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(title).font(.headline)
                Text(item.recordedMS.instant.formatted(date: .abbreviated, time: .standard))
                    .font(.callout).foregroundStyle(.secondary)
                Text(verbatim: item.reason).font(.callout).foregroundStyle(.secondary)
                Divider()
                Text(verbatim: item.content.title).font(.title3.bold())
                if changed {
                    Label(tr("Text changed"), systemImage: "text.badge.checkmark")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if !item.content.text.isEmpty {
                    Text(verbatim: item.content.text).textSelection(.enabled)
                }
                ForEach(item.content.fragments) { fragment in
                    let same = other.content.fragments.contains(fragment)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(fragment.location).font(.caption.monospacedDigit())
                        Text(verbatim: fragment.quote).textSelection(.enabled)
                        if !same { Text(tr("Changed excerpt")).font(.caption.bold()) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(7)
                    .background(same ? Color.clear : Color.accentColor.opacity(0.12),
                                in: RoundedRectangle(cornerRadius: 6))
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.frame(maxWidth: .infinity)
    }
}
