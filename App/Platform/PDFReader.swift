import AppKit
import LifeCore
import PDFKit
import SwiftUI

struct PDFReader: View {
    let workspace: Workspace
    let session: OpenLibrary
    let record: Record
    let reference: Reference
    let editable: Bool
    @State private var document: PDFDocument?
    @State private var page = 1
    @State private var selecting = false
    @State private var issue: String?
    @State private var zoom = 1.0

    private var anchor: LifeCore.Anchor? { record.fragment(reference)?.anchor }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let issue {
                Label(issue, systemImage: "exclamationmark.triangle")
                Button(tr("Export Original…")) { workspace.exportOriginal(record) }
            } else if let document {
                controls(document)
                PDFPane(document: document, number: page, zoom: zoom, selected: anchor,
                        selecting: selecting) { captured, quote in
                    selecting = false
                    workspace.prompt = Prompt(.addRegion(record, captured, quote))
                }
                .frame(minHeight: 320, idealHeight: 440, maxHeight: 520)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                if selecting {
                    Text(tr("Drag across one page. Check the extracted quote before saving."))
                        .font(.callout).foregroundStyle(.secondary)
                }
            } else { ProgressView(tr("Reading PDF…")) }
        }
        .task(id: reference) { await load() }
        .onChange(of: zoom) { _, scale in
            if workspace.focus == reference { workspace.context.rememberPosition(zoom: scale) }
        }
    }

    private func controls(_ document: PDFDocument) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Button { page -= 1 } label: {
                    Label(tr("Previous page"), systemImage: "chevron.left")
                }.disabled(page <= 1)
                    .accessibilityIdentifier("pdf.previous")
                Text(fmt("%lld of %lld", page, document.pageCount)).monospacedDigit()
                Button { page += 1 } label: {
                    Label(tr("Next page"), systemImage: "chevron.right")
                }.disabled(page >= document.pageCount)
                Spacer()
                Button { zoom = max(0.5, zoom / 1.25) } label: {
                    Label(tr("Zoom out"), systemImage: "minus.magnifyingglass")
                }
                Button { zoom = 1 } label: {
                    Label(tr("Fit to page"), systemImage: "arrow.down.right.and.arrow.up.left")
                }
                Button { zoom = min(5, zoom * 1.25) } label: {
                    Label(tr("Zoom in"), systemImage: "plus.magnifyingglass")
                }
            }
            .labelStyle(.iconOnly).controlSize(.small)
            if editable {
                HStack {
                    Button(selecting ? tr("Cancel Region") : tr("Select Region")) { selecting.toggle() }
                    Button(tr("Enter Region…")) {
                        guard let current = document.page(at: page - 1) else { return }
                        let initial = LifeCore.Anchor.pdf(page: page, x: 0, y: 0, width: 1, height: 1, rotation: current.rotation)
                        workspace.prompt = Prompt(.addRegion(record, initial, ""))
                    }
                }.controlSize(.small)
            }
        }
    }

    private func load() async {
        do {
            let bytes = try await session.store.original(record.ref)
            try Task.checkCancellation()
            guard let pdf = PDFDocument(data: bytes), pdf.pageCount > 0, !pdf.isLocked else {
                issue = tr("The PDF cannot be opened or is password protected.")
                return
            }
            if let anchor, case let .pdf(number, _, _, _, _, _) = anchor {
                guard number <= pdf.pageCount, let target = pdf.page(at: number - 1) else {
                    throw LibraryError.invalidAnchor
                }
                _ = try PDFRegion.rect(for: anchor, box: target.bounds(for: .cropBox),
                                       page: number, rotation: target.rotation)
                page = number
            }
            zoom = workspace.context.navigation.current?.zoom ?? 1
            document = pdf
        } catch is CancellationError { }
        catch { issue = userMessage(error) }
    }
}

private struct PDFPane: NSViewRepresentable {
    let document: PDFDocument
    let number: Int
    let zoom: Double
    let selected: LifeCore.Anchor?
    let selecting: Bool
    let capture: @MainActor (LifeCore.Anchor, String) -> Void

    func makeNSView(context: Context) -> PDFContainer {
        PDFContainer(frame: .zero)
    }

    func updateNSView(_ container: PDFContainer, context: Context) {
        container.overlay.capture = capture
        container.overlay.isHidden = !selecting
        container.display(document, number: number, zoom: zoom, selected: selected)
    }
}

private final class SourcePDFView: PDFView {
    // An imported PDF may contain actions or external destinations. The reader only navigates pages.
    override func perform(_ action: PDFAction) {}
}

private final class PDFContainer: NSView {
    private let pdf = SourcePDFView(frame: .zero)
    let overlay = RegionOverlay(frame: .zero)
    private var lastNumber: Int?
    private var zoom: Double = 1
    private var focus: CGRect?
    private var needsFocus = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        pdf.displayMode = .singlePage
        pdf.displayBox = .cropBox
        pdf.autoScales = true
        pdf.autoresizingMask = [.width, .height]
        pdf.frame = bounds
        addSubview(pdf)
        overlay.view = pdf
        overlay.autoresizingMask = [.width, .height]
        overlay.frame = bounds
        addSubview(overlay)
    }

    required init?(coder: NSCoder) { return nil }

    func display(_ document: PDFDocument, number: Int, zoom: Double, selected: LifeCore.Anchor?) {
        guard let page = document.page(at: number - 1) else { return }
        let newDocument = pdf.document !== document
        if newDocument {
            pdf.document = document
            if let selected, case let .pdf(n, _, _, _, _, _) = selected,
               let target = document.page(at: n - 1),
               let rect = try? PDFRegion.rect(for: selected, box: target.bounds(for: .cropBox),
                                              page: n, rotation: target.rotation) {
                let mark = PDFAnnotation(bounds: rect, forType: .square, withProperties: nil)
                mark.color = NSColor.controlAccentColor
                mark.interiorColor = NSColor.controlAccentColor.withAlphaComponent(0.16)
                let border = PDFBorder()
                border.lineWidth = 2
                mark.border = border
                target.addAnnotation(mark)
                focus = rect
            }
        }
        guard newDocument || lastNumber != number || self.zoom != zoom else { return }
        self.zoom = zoom
        lastNumber = number
        pdf.go(to: page)
        if let selected, case let .pdf(n, _, _, _, _, _) = selected {
            needsFocus = number == n
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard bounds.width > 0, bounds.height > 0, let page = pdf.currentPage else { return }
        let factor = pdf.scaleFactorForSizeToFit * zoom
        if factor > 0, abs(pdf.scaleFactor - factor) > 0.0001 {
            pdf.autoScales = false
            pdf.scaleFactor = factor
        }
        if needsFocus, let focus {
            needsFocus = false
            pdf.go(to: focus, on: page)
        }
    }
}

private final class RegionOverlay: NSView {
    weak var view: PDFView?
    var capture: (@MainActor (LifeCore.Anchor, String) -> Void)?
    private var origin: CGPoint?
    private var selection = CGRect.zero

    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }

    override func mouseDown(with event: NSEvent) {
        origin = convert(event.locationInWindow, from: nil)
        selection = .zero
    }

    override func mouseDragged(with event: NSEvent) {
        guard let origin else { return }
        let end = convert(event.locationInWindow, from: nil)
        selection = CGRect(x: origin.x, y: origin.y, width: end.x - origin.x, height: end.y - origin.y).standardized
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        defer { origin = nil; selection = .zero; needsDisplay = true }
        guard let origin, let view, let document = view.document,
              let page = view.page(for: convert(origin, to: view), nearest: false),
              selection.width >= 3, selection.height >= 3 else { return }
        let idx = document.index(for: page)
        guard idx != NSNotFound else { return }
        let box = page.bounds(for: .cropBox)
        let rect = view.convert(convert(selection, to: view), to: page).intersection(box)
        guard let anchor = try? PDFRegion.anchor(rect: rect, page: idx + 1, box: box, rotation: page.rotation)
        else { return }
        let quote = page.selection(for: rect)?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        capture?(anchor, quote)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !selection.isEmpty else { return }
        NSColor.controlAccentColor.withAlphaComponent(0.18).setFill()
        NSColor.controlAccentColor.setStroke()
        let path = NSBezierPath(rect: selection)
        path.lineWidth = 2
        path.fill()
        path.stroke()
    }
}
