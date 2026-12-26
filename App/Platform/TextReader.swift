import AppKit
import LifeCore
import SwiftUI

/// NSTextView owns the transient responder selection. Only validated UTF-16 ranges leave the bridge.
private struct SelectableDocument: NSViewRepresentable {
    let text: String
    let size: CGFloat
    let highlight: NSRange?
    @Binding var range: NSRange

    func makeCoordinator() -> Coordinator { Coordinator(selection: $range) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.allowsUndo = false
        view.drawsBackground = false
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true
        view.textContainerInset = NSSize(width: 0, height: 6)
        view.textContainer?.lineFragmentPadding = 0
        view.font = NSFont.systemFont(ofSize: size)
        view.textColor = .labelColor
        view.usesFindBar = true
        view.isAutomaticLinkDetectionEnabled = false
        view.string = text
        view.setAccessibilityLabel(tr("Record text"))
        view.delegate = context.coordinator
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView else { return }
        if view.font?.pointSize != size { view.font = NSFont.systemFont(ofSize: size) }
        if view.string != text { view.string = text }
        if let range = highlight, context.coordinator.applied != range,
           Range(range, in: text) != nil {
            context.coordinator.applied = range
            view.setSelectedRange(range)
            Task { @MainActor [weak view] in
                view?.scrollRangeToVisible(range)
                view?.showFindIndicator(for: range)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        private let selection: Binding<NSRange>
        var applied: NSRange?

        init(selection: Binding<NSRange>) { self.selection = selection }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            let range = view.selectedRange()
            Task { @MainActor [weak self] in self?.selection.wrappedValue = range }
        }
    }
}

struct TextReader: View {
    let workspace: Workspace
    let record: Record
    let reference: Reference
    @AppStorage("LifeOSReadingSize") private var readingSize = 13.0
    @State private var range = NSRange(location: 0, length: 0)

    private var highlight: NSRange? {
        guard let selected = record.fragment(reference),
              case let .text(_, location, length, _, _) = selected.anchor else { return nil }
        return NSRange(location: location, length: length)
    }

    private var proposedHeight: CGFloat {
        let lines = min(17, max(2, record.content.text.utf16.count / 45 + 2,
                                record.content.text.prefix(2_048).filter(\.isNewline).count + 1))
        return CGFloat(lines) * (min(22, max(12, readingSize)) + 8) + 12
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SelectableDocument(text: record.content.text, size: CGFloat(min(22, max(12, readingSize))), highlight: highlight, range: $range)
                .frame(height: proposedHeight)
            if range.length > 0, range != highlight, record.content.fields["locked"] != "true" {
                Button {
                    workspace.run(tr("Saving excerpt…")) { workspace in
                        let part = try TextAnchors.make(record.content.text, range: range)
                        try await workspace.add(part, to: record)
                    }
                } label: {
                    Label(tr("Save Selected Text as Excerpt"), systemImage: "text.badge.plus")
                }
                .controlSize(.small)
            }
        }
    }
}
