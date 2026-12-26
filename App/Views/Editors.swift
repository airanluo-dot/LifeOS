import LifeCore
import SwiftUI

struct ImportSheet: View {
    let workspace: Workspace
    let batch: ImportBatch
    @State private var selected: Set<UUID>
    @State private var space: Space = .personal

    init(workspace: Workspace, batch: ImportBatch) {
        self.workspace = workspace
        self.batch = batch
        _selected = State(initialValue: batch.initialSelection)
        _space = State(initialValue: batch.target?.space ?? .personal)
    }

    var body: some View {
        ActionSheetBody(batch.hasFolders ? tr("Import Files and Folders") : tr("Import Files"), confirm: fmt("Import %lld", selected.count),
                        enabled: !selected.isEmpty, width: 540) {
            try await workspace.importBatch(batch, selected: selected, into: space)
        } content: {
            HStack {
                Text(fmt("%lld items · %@", batch.items.count,
                         ByteCountFormatter.string(fromByteCount: Int64(batch.totalBytes), countStyle: .file)))
                Spacer()
                SpacePicker(space: $space).fixedSize()
            }
            if let target = batch.target {
                LabeledContent(tr("Destination"), value: target.content.title).lineLimit(1)
            }
            if batch.skippedHidden > 0 {
                Label(fmt("Skipped %lld hidden files or directories.", batch.skippedHidden),
                      systemImage: "eye.slash").font(.callout).foregroundStyle(.secondary)
            }
            List(batch.items) { entry in
                Toggle(isOn: Binding(get: { selected.contains(entry.id) }, set: { on in
                    selected = batch.toggling(entry, on: on, selection: selected)
                })) {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(entry.path, systemImage: entry.isFolder ? "folder" : Kind.symbol(entry.kind))
                            .lineLimit(2).truncationMode(.middle)
                        if entry.isFolder {
                            Text(tr("Folder · Select or clear its whole branch."))
                                .font(.callout).foregroundStyle(.secondary)
                        } else if let subtitle = entry.subtitle, entry.companion.map(selected.contains) == true {
                            Text(fmt("%@ · %lld timed excerpts", subtitle, entry.content.fragments.count))
                                .font(.callout).foregroundStyle(.secondary)
                        } else if ["audio", "video"].contains(entry.kind) {
                            Text(tr("No unique, readable timed transcript matched. Media only."))
                                .font(.callout).foregroundStyle(.secondary)
                        } else if !entry.content.text.isEmpty {
                            Text(verbatim: String(entry.content.text.prefix(160)))
                                .lineLimit(2).font(.callout).foregroundStyle(.secondary)
                        } else {
                            Text(tr("Original file")).font(.callout).foregroundStyle(.secondary)
                        }
                        if entry.duplicate {
                            Text(tr("Matching bytes found. Keeping this item creates a separate record."))
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    }
                }
                .toggleStyle(.checkbox)
                .padding(.vertical, 5)
            }
            .frame(height: batch.target != nil || batch.skippedHidden > 0 ? 212 : 255).listStyle(.inset)
            Text(tr("Only checked items are copied. Folders keep their hierarchy. Selected captions are also attached to matching media."))
                .font(.callout).foregroundStyle(.secondary)
        }
    }
}

struct SpacePicker: View {
    @Binding var space: Space

    var body: some View {
        Picker(tr("Space"), selection: $space) {
            ForEach(Space.allCases, id: \.self) { scope in
                Text(scope.title).tag(scope)
            }
        }
    }
}

struct RecordEditor: View {
    let workspace: Workspace
    let record: Record?
    let kind: String
    let draft: AtlasDraft?
    @State private var keepPosition = true
    @State private var title: String
    @State private var text: String
    @State private var space: Space
    @State private var scope: String
    @State private var reason = tr("Edit")
    @State private var hasDate: Bool
    @State private var occurrence: Date
    @State private var includeSelection = false
    @State private var disallowMemory: Bool
    @State private var request = UUID()

    init(workspace: Workspace, record: Record?, kind: String, draft: AtlasDraft? = nil) {
        self.workspace = workspace
        self.draft = draft
        self.record = record
        self.kind = kind
        _title = State(initialValue: record?.content.title ?? "")
        _text = State(initialValue: record?.content.text ?? "")
        _space = State(initialValue: record?.space ?? draft?.parent?.space ?? .personal)
        _scope = State(initialValue: record?.content.fields["scope"] ?? "")
        _hasDate = State(initialValue: EventDateEditor.hasDate(record?.content, kind: kind))
        _occurrence = State(initialValue: record?.content.occurredMS?.instant ?? draft?.sourceMS?.instant ?? .now)
        _disallowMemory = State(initialValue: record?.content.fields["memory"] == "excluded")
    }

    private var valid: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        (kind != "claim" || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    var body: some View {
        ActionSheetBody(record == nil ? fmt("New %@", Kind.name(kind)) : fmt("Edit %@", Kind.name(kind)),
                        enabled: valid, width: 575, submit: save) {
            if let folder = draft?.parent {
                LabeledContent(tr("Destination")) { Text(verbatim: folder.title).lineLimit(1) }
            }
            TextField(tr("Title"), text: $title).textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("editor.title")
            if kind == "claim" {
                TextField(tr("Scope, such as a course or project"), text: $scope)
                    .textFieldStyle(.roundedBorder)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(kind == "claim" ? tr("What is the claim?") : tr("Text"))
                    .font(.callout).foregroundStyle(.secondary)
                TextEditor(text: $text)
                    .accessibilityLabel(tr("Record text"))
                    .font(.body).frame(height: 165)
                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(.quaternary))
            }
            HStack {
                SpacePicker(space: $space).disabled(record != nil).fixedSize()
                if space != .restricted {
                    Toggle(tr("Exclude from agent memory"), isOn: $disallowMemory)
                        .disabled(["quarantined", "lockedOut"].contains(record?.content.fields["memory"]))
                } else {
                    Label(tr("Not available to agents"), systemImage: "lock")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            HStack {
                Toggle(tr("Event time"), isOn: $hasDate)
                if hasDate {
                    if let stamp = draft?.sourceMS, keepPosition {
                        Text(verbatim: AtlasDates.label(stamp, template: "!yyyy-MM-dd HH:mm:ss.SSS zzz"))
                            .monospacedDigit().accessibilityIdentifier("editor.timelinePosition")
                        Button(tr("Edit Time…")) { keepPosition = false }
                    } else {
                        DatePicker(tr("Event time"), selection: $occurrence).labelsHidden()
                        if draft?.sourceMS != nil {
                            Button(tr("Use Timeline Position")) { keepPosition = true }
                        }
                    }
                }
            }
            if record == nil && ["project", "canvas"].contains(kind) && !workspace.selection.isEmpty {
                Toggle(fmt("Include all %lld collected items", workspace.selection.count), isOn: $includeSelection)
            }
            if record != nil {
                TextField(tr("Reason for this change"), text: $reason).textFieldStyle(.roundedBorder)
                Text(tr("A new version is saved. Existing citations keep their original location."))
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func save() async throws {
        let old = record?.content ?? Content(title: title, fields: ["origin": "user"])
        let updated = text
        var body = await Task.detached(priority: .userInitiated) {
            TextAnchors.revised(old, text: updated)
        }.value
        body.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if kind == "claim" { body.fields["scope"] = scope.isEmpty ? nil : scope }
        if !["quarantined", "lockedOut"].contains(body.fields["memory"]) {
            body.fields["memory"] = disallowMemory ? "excluded" : nil
        }
        if let draft {
            if includeSelection { body.links = workspace.selection }
            try draft.applyTime(to: &body, date: hasDate ? occurrence : nil, exact: keepPosition)
            try await workspace.commitDraft(draft, body: body, space: space)
            return
        }
        try EventDateEditor.apply(hasDate ? occurrence : nil, to: &body)
        if let record {
            try await workspace.write(.revise(base: record.ref, content: body), reason: reason, request: request)
        } else {
            if includeSelection { body.links = workspace.selection }
            let destination: Destination = switch kind {
            case "claim": .claims
            case "project": .projects
            case "canvas": .boards
            case "event": .timeline
            default: .library
            }
            try await workspace.write(.create(kind: kind, space: space, content: body),
                                      reason: tr("Create item"), destination: destination, request: request)
        }
    }
}

struct TranscriptEditor: View {
    let workspace: Workspace
    let record: Record
    @State private var cues: [Cue]
    @State private var reason = tr("Correct transcript")
    @State private var issue: String?

    init(workspace: Workspace, record: Record) {
        self.workspace = workspace
        self.record = record
        _cues = State(initialValue: record.content.fragments.compactMap(Cue.init))
    }

    var body: some View {
        ActionSheetBody(tr("Edit Transcript"),
                        enabled: !cues.isEmpty && cues.allSatisfy(\.valid) && !reason.isEmpty, width: 630) {
            try await workspace.updateTranscript(cues, of: record, reason: reason)
        } content: {
            HStack {
                Text(tr("Start and end times are in milliseconds.")).font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button(tr("Import SRT or VTT…")) { Task { await readCaptions() } }
                Button(tr("Add Line")) {
                    let start = min(cues.last?.end ?? 0, Int.max - 1_000)
                    cues.append(Cue(start: start, end: start + 1_000))
                }
            }
            if let issue { InlineIssue(text: issue) }
            List {
                ForEach($cues) { $cue in
                    VStack(alignment: .leading, spacing: 7) {
                        HStack {
                            TextField(tr("Start"), value: $cue.start, format: .number.grouping(.never))
                                .frame(width: 100).accessibilityLabel(tr("Start"))
                            Image(systemName: "arrow.right").foregroundStyle(.secondary)
                            TextField(tr("End"), value: $cue.end, format: .number.grouping(.never))
                                .frame(width: 100).accessibilityLabel(tr("End"))
                            Spacer()
                            Button { move(cue.id, by: -1) } label: {
                                Label(tr("Move up"), systemImage: "chevron.up")
                            }.disabled(cue.id == cues.first?.id)
                            Button { move(cue.id, by: 1) } label: {
                                Label(tr("Move down"), systemImage: "chevron.down")
                            }.disabled(cue.id == cues.last?.id)
                            Button { cues.removeAll { $0.id == cue.id } } label: {
                                Label(tr("Remove line"), systemImage: "minus.circle")
                            }
                        }.labelStyle(.iconOnly).buttonStyle(.borderless)
                        TextField(tr("Transcribed words"), text: $cue.text, axis: .vertical)
                            .lineLimit(1...5)
                        if !cue.valid { InlineIssue(text: tr("Enter text and a valid time range.")) }
                    }
                    .padding(.vertical, 6)
                }
            }.frame(height: 295).listStyle(.inset)
            TextField(tr("Reason for this change"), text: $reason).textFieldStyle(.roundedBorder)
            Text(tr("Changing line order does not change playback times. Existing citations keep the previous version."))
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func move(_ id: UUID, by offset: Int) {
        guard let index = cues.firstIndex(where: { $0.id == id }), cues.indices.contains(index + offset) else { return }
        cues.swapAt(index, index + offset)
    }

    private func readCaptions() async {
        guard let url = await FilePanels.files(tr("Choose a UTF-8 SRT or VTT transcript.")).first else { return }
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                let bytes = try FileAccess.read(url, limit: 4 * 1_024 * 1_024)
                guard let string = String(data: bytes, encoding: .utf8) else { throw LibraryError.malformed }
                return try ImportItem.cues(string).compactMap(Cue.init)
            }.value
            cues = result
            issue = nil
        } catch { issue = userMessage(error) }
    }
}

struct RegionEditor: View {
    let workspace: Workspace
    let record: Record
    let page: Int
    let rotation: Int
    @State private var x: Double
    @State private var y: Double
    @State private var width: Double
    @State private var height: Double
    @State private var quote: String

    init(workspace: Workspace, record: Record, anchor: LifeCore.Anchor, quote: String) {
        self.workspace = workspace
        self.record = record
        let values: (Int, Double, Double, Double, Double, Int)
        if case let .pdf(p, x, y, w, h, r) = anchor { values = (p, x, y, w, h, r) }
        else { values = (0, 0, 0, 0, 0, 0) }
        page = values.0
        rotation = values.5
        _x = State(initialValue: values.1 * 100)
        _y = State(initialValue: values.2 * 100)
        _width = State(initialValue: values.3 * 100)
        _height = State(initialValue: values.4 * 100)
        _quote = State(initialValue: quote)
    }

    private var valid: Bool {
        page > 0 && x >= 0 && y >= 0 && width > 0 && height > 0 &&
        x + width <= 100.00000001 && y + height <= 100.00000001 &&
        !quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        ActionSheetBody(fmt("Mark Region on Page %lld", page), enabled: valid) {
            let anchor = LifeCore.Anchor.pdf(page: page, x: x / 100, y: y / 100, width: width / 100,
                                    height: height / 100, rotation: rotation)
            try await workspace.add(Fragment(quote: quote, anchor: anchor), to: record)
        } content: {
            Text(tr("Percent of the cropped page, measured from the lower left."))
                .foregroundStyle(.secondary)
            HStack {
                field(tr("Left"), value: $x)
                field(tr("Bottom"), value: $y)
                field(tr("Width"), value: $width)
                field(tr("Height"), value: $height)
            }
            Text(tr("Confirm the exact words in this region."))
            TextEditor(text: $quote).frame(height: 90)
                .accessibilityLabel(tr("Quote"))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(.quaternary))
        }
    }

    private func field(_ label: String, value: Binding<Double>) -> some View {
        VStack(alignment: .leading) {
            Text(label).font(.caption)
            TextField(label, value: value, format: .number.precision(.fractionLength(0...4)))
        }
    }
}
