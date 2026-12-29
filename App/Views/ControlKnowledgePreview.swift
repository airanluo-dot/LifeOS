import AppKit
import LifeAgent
import LifeCore
import SwiftUI

/// Only new files are selected initially. Appending a revision is a separate
/// decision in the comparison sheet, after loading its exact previous version.
struct ControlKnowledgePreview: View {
    let resources: ControlResources
    let preview: KnowledgePreview
    let cancel: @MainActor () -> Void
    let commit: @MainActor (Set<UUID>) -> Void
    @State private var selected: Set<UUID>
    @State private var inspecting: KnowledgeItem?
    @State private var filter: KnowledgeState?

    init(resources: ControlResources, preview: KnowledgePreview, cancel: @escaping @MainActor () -> Void,
         commit: @escaping @MainActor (Set<UUID>) -> Void) {
        self.resources = resources
        self.preview = preview
        self.cancel = cancel
        self.commit = commit
        _selected = State(initialValue: preview.suggested)
    }

    private var visible: [KnowledgeItem] {
        guard let filter else { return preview.items }
        return preview.items.filter { $0.state == filter }
    }

    private var revisions: Int {
        preview.items.filter { selected.contains($0.id) && $0.state == .changed }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: "\(preview.name) · \(preview.space.title)").font(.title2.bold())
            if let sha = preview.commitSHA {
                Text(verbatim: sha).font(.caption.monospaced()).textSelection(.enabled)
            }
            Text(tr("Compare changes before adding versions. Missing files stay in the library."))
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Picker(tr("Show"), selection: $filter) {
                    Text(tr("All")).tag(KnowledgeState?.none)
                    ForEach(KnowledgeState.allCases, id: \.self) { state in
                        Text(fmt("%@ · %lld", state.controlTitle, preview.items.filter { $0.state == state }.count))
                            .tag(Optional(state))
                    }
                }
                .frame(maxWidth: 225)
                Spacer()
                Button(tr("Select New Only")) { selected = preview.suggested }
                    .disabled(selected == preview.suggested)
                Button(tr("Clear")) { selected.removeAll() }.disabled(selected.isEmpty)
            }
            List(visible) { item in
                row(item)
            }
            .listStyle(.inset)
            .overlay {
                if visible.isEmpty {
                    ContentUnavailableView(tr("No matching documents"), systemImage: "doc.text.magnifyingglass")
                }
            }
            Text(fmt("%lld selected · %lld revisions · %lld skipped entries", selected.count, revisions, preview.skipped))
                .font(.callout.monospacedDigit())
            Divider()
            HStack {
                Text(fmt("Expires %@", preview.expires.formatted(date: .omitted, time: .standard)))
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(tr("Cancel"), action: cancel).keyboardShortcut(.cancelAction)
                Button(tr("Import Selected")) { commit(selected) }
                    .disabled(selected.isEmpty)
                    .accessibilityIdentifier("control.knowledge.import")
            }
        }
        .sheet(item: $inspecting) { item in
            KnowledgeComparison(resources: resources, item: item, selected: $selected)
        }
    }

    private func row(_ item: KnowledgeItem) -> some View {
        HStack {
            if item.state == .changed && !selected.contains(item.id) {
                Image(systemName: "eye").accessibilityHidden(true)
            } else if item.selectable {
                Toggle(isOn: selection(item)) {
                    Text(verbatim: item.path)
                }
                .labelsHidden()
                .accessibilityLabel(Text(verbatim: item.path))
                .accessibilityIdentifier("control.knowledge.selected")
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: item.path).lineLimit(2).truncationMode(.middle)
                HStack {
                    Label(item.state.controlTitle, systemImage: item.state.controlSymbol)
                    Text(ByteCountFormatter.string(fromByteCount: Int64(item.bytes), countStyle: .file))
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button(item.state == .changed ? tr("Compare…") : tr("Review…")) { inspecting = item }
                .buttonStyle(.bordered).controlSize(.small)
                .accessibilityIdentifier("control.knowledge.inspect")
                .accessibilityHint(Text(verbatim: item.path))
        }
        .padding(.vertical, 5)
    }

    private func selection(_ item: KnowledgeItem) -> Binding<Bool> {
        Binding(get: { selected.contains(item.id) }, set: { value in
            if !value { selected.remove(item.id) }
            else if item.state == .new || item.state == .duplicate { selected.insert(item.id) }
        })
    }
}

private struct KnowledgeComparison: View {
    let resources: ControlResources
    let item: KnowledgeItem
    @Binding var selected: Set<UUID>
    @Environment(\.dismiss) private var dismiss
    @State private var previous: Record?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: item.path).font(.headline).lineLimit(4).textSelection(.enabled)
            Label(item.state.controlTitle, systemImage: item.state.controlSymbol)
            if let issue = item.issue { InlineIssue(text: controlKnowledgeMessage(issue)) }
            if item.state == .changed {
                Text(item.match == .declaredID
                     ? tr("The external document ID matches. Confirm that this is the same document.")
                     : tr("Only the relative path matches. Confirm that these are versions of the same document."))
            } else if item.state == .duplicate {
                Text(tr("Importing this copy creates a separate document with its own reference."))
            } else if item.state == .missing {
                Text(tr("This document is missing from the source. The saved version will be kept."))
            }
            HStack(alignment: .top, spacing: 12) {
                if item.previous != nil {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(tr("Saved version")).font(.headline)
                        if let previous {
                            Text(verbatim: previous.content.fields["knowledge.path"] ?? previous.content.title)
                                .font(.caption).lineLimit(2).textSelection(.enabled)
                            Text(verbatim: previous.revision.uuidString)
                                .font(.caption.monospaced()).textSelection(.enabled)
                            SourceText(text: previous.content.text, label: tr("Saved version"))
                        } else if let failure { InlineIssue(text: failure) }
                        else { ProgressView().controlSize(.small) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if item.state != .missing {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(tr("Incoming text")).font(.headline)
                        SourceText(text: item.text, label: tr("Incoming text"))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxHeight: .infinity)
            Divider()
            HStack {
                Spacer()
                Button(tr("Close")) { dismiss() }.keyboardShortcut(.cancelAction)
                if item.selectable {
                    if selected.contains(item.id) {
                        Button(tr("Deselect")) {
                            selected.remove(item.id)
                            dismiss()
                        }
                    } else {
                        Button(item.state == .changed ? tr("Select as New Version") : tr("Select")) {
                            selected.insert(item.id)
                            dismiss()
                        }
                        .disabled(item.state == .changed && previous == nil)
                        .accessibilityIdentifier("control.knowledge.selectVersion")
                    }
                }
            }
        }
        .padding(20)
        .frame(minWidth: 530, idealWidth: 700, minHeight: 390, idealHeight: 490)
        .task(id: item.id) {
            do { previous = try await resources.previous(item) }
            catch { failure = controlKnowledgeMessage(error) }
        }
    }
}

/// Native read-only plain text with selection and Find. No attributed data or
/// link detection from an untrusted Markdown/JSON source reaches the renderer.
private struct SourceText: NSViewRepresentable {
    let text: String
    let label: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.allowsUndo = false
        view.usesFindBar = true
        view.isAutomaticLinkDetectionEnabled = false
        view.font = .systemFont(ofSize: NSFont.systemFontSize)
        view.textColor = .labelColor
        view.textContainerInset = NSSize(width: 5, height: 6)
        view.setAccessibilityLabel(label)
        view.string = text
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView else { return }
        if view.string != text { view.string = text }
    }
}
