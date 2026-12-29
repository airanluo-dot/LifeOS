import LifeAgent
import LifeCore
import SwiftUI

/// Input order belongs to this request, never to the library's navigation
/// basket. Show the actual pinned version and location for every ordinal.
struct ControlInputs: View {
    let nav: ControlNavigator
    let workflow: SavedWorkflow
    let scheduled: Bool

    private struct Search: Equatable { let query: String; let offset: Int }
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ControlInputDraft
    @State private var query = ""
    @State private var offset = 0
    @State private var matches = [Excerpt]()
    @State private var busy = false
    @State private var issue: String?
    @State private var searching = false
    @State private var trigger = 0
    @State private var due = Date.now.addingTimeInterval(3_600)
    @State private var period = 60
    @State private var skip = false
    @State private var name: String

    init(nav: ControlNavigator, workflow: SavedWorkflow, scheduled: Bool) {
        self.nav = nav
        self.workflow = workflow
        self.scheduled = scheduled
        _draft = State(initialValue: ControlInputDraft(selection: nav.workspace.selection))
        _name = State(initialValue: workflow.value.name)
    }

    private var triggerValue: ControlTrigger {
        let ms = Int64(due.timeIntervalSince1970 * 1_000)
        switch trigger {
        case 0: return .once(atMS: ms)
        case 1: return .interval(nextMS: ms, periodMS: Int64(period) * 60_000, missed: skip ? .skip : .coalesce)
        case 2: return .editedSources
        default: return .networkRestored
        }
    }

    private var enough: Bool {
        let minimum = workflow.value.nodes.flatMap { $0.inputIndices ?? [] }.max() ?? 0
        return draft.inputs.count >= minimum && draft.inputs.count <= 64 &&
            (!scheduled || !draft.inputs.isEmpty && (trigger != 2 || draft.inputs.allSatisfy { $0.fragment == nil }))
    }

    var body: some View {
        ControlPanel(scheduled ? tr("New Schedule") : tr("New Run"), issue: issue, busy: busy) {
            ControlHeading(title: workflow.value.name, symbol: "point.3.connected.trianglepath.dotted",
                           caption: fmt("%lld steps · %lld Agents", workflow.value.nodes.count, workflow.value.agentIDs.count))
            if scheduled { schedule }
            Divider()
            selection
            Divider()
            sourceBrowser
        } actions: {
            Text(fmt("%lld selected", draft.inputs.count)).foregroundStyle(.secondary)
            Spacer()
            Button(tr("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
            Button(scheduled ? tr("Save Schedule") : tr("Prepare Run")) { submit() }
                .keyboardShortcut(.defaultAction).disabled(!enough)
                .accessibilityIdentifier("control.prepare")
        }
        .onChange(of: query) { offset = 0 }
        .task(id: Search(query: query, offset: offset)) {
            let search = Search(query: query, offset: offset)
            searching = true
            do {
                try await Task.sleep(for: .milliseconds(180))
                let hits = try await ControlInputDraft.search(search.query, library: nav.host.library, offset: search.offset)
                try Task.checkCancellation()
                matches = hits
            } catch is CancellationError { return }
            catch { issue = controlMessage(error) }
            searching = false
        }
    }

    @ViewBuilder private var schedule: some View {
        TextField(tr("Schedule name"), text: $name)
        Picker(tr("Trigger"), selection: $trigger) {
            Text(tr("Once")).tag(0)
            Text(tr("Repeat at an interval")).tag(1)
            Text(tr("When the owner edits a source")).tag(2)
            Text(tr("When connectivity returns")).tag(3)
        }
        if trigger < 2 { DatePicker(tr("Next due"), selection: $due) }
        if trigger == 1 {
            Stepper(fmt("Every %lld minutes", period), value: $period, in: 1...525_600)
            Toggle(tr("Skip missed intervals instead of combining them"), isOn: $skip)
        }
        if trigger == 2 {
            Text(tr("Only whole source items can be watched. Check the new text before approving."))
                .foregroundStyle(.secondary)
        }
        Text(tr("Saving a schedule does not start it. Choose a watching mode while this library is open."))
            .font(.callout).foregroundStyle(.secondary)
    }

    @ViewBuilder private var selection: some View {
        HStack {
            Label(tr("Inputs in workflow order"), systemImage: "list.number").font(.headline)
            Spacer()
            if nav.session.location.sample {
                Button(tr("Use Example Evidence")) {
                    busy = true
                    Task {
                        defer { busy = false }
                        do {
                            let pins = try await ControlInputDraft.example(in: nav.host.library)
                            draft = ControlInputDraft(selection: pins)
                            issue = nil
                        } catch { issue = controlMessage(error) }
                    }
                }.accessibilityIdentifier("control.exampleInputs")
            }
            if !draft.inputs.isEmpty {
                Button(tr("Clear")) { draft = ControlInputDraft(selection: []) }
            }
        }
        let highest = workflow.value.nodes.flatMap { $0.inputIndices ?? [] }.max() ?? 0
        if highest > 0 {
            Text(fmt("This workflow uses input numbers up to %lld.", highest)).font(.callout).foregroundStyle(.secondary)
        }
        if draft.inputs.count > 64 { InlineIssue(text: tr("Select up to 64 sources.")) }
        if draft.inputs.isEmpty {
            Text(tr("Add items or fragments below. Collected references are preselected when you open this sheet."))
                .font(.callout).foregroundStyle(.secondary)
        }
        ForEach(Array(draft.inputs.enumerated()), id: \.element) { index, pin in
            HStack(alignment: .center, spacing: 12) {
                Text((index + 1).formatted()).monospacedDigit().foregroundStyle(.secondary)
                ControlInputLabel(library: nav.host.library, ref: pin)
                Spacer()
                Button { draft.move(index, by: -1) } label: { Image(systemName: "arrow.up") }
                    .disabled(index == 0).accessibilityLabel(tr("Move Up"))
                Button { draft.move(index, by: 1) } label: { Image(systemName: "arrow.down") }
                    .disabled(index + 1 == draft.inputs.count).accessibilityLabel(tr("Move Down"))
                Button { draft.remove(pin) } label: { Image(systemName: "minus.circle") }
                    .accessibilityLabel(tr("Remove from this request"))
            }.buttonStyle(.borderless)
        }
    }

    @ViewBuilder private var sourceBrowser: some View {
        HStack {
            TextField(tr("Search library"), text: $query).textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("control.inputSearch")
            if searching { ProgressView().controlSize(.small) }
            Button { offset = max(0, offset - 30) } label: { Image(systemName: "chevron.left") }
                .disabled(offset == 0).accessibilityLabel(tr("Previous page"))
            Button { offset += 30 } label: { Image(systemName: "chevron.right") }
                .accessibilityLabel(tr("Next page"))
        }
        if matches.isEmpty && !searching {
            Text(tr("No eligible sources on this page.")).foregroundStyle(.secondary)
        }
        LazyVStack(alignment: .leading, spacing: 12) {
            ForEach(matches, id: \.ref) { item in
                ControlInputCandidate(entry: item, library: nav.host.library, draft: $draft)
                Divider()
            }
        }
    }

    private func submit() {
        busy = true
        issue = nil
        Task {
            defer { busy = false }
            do {
                if scheduled {
                    let rule = ControlSchedule(name: name, workflow: workflow.ref, inputs: draft.inputs, trigger: triggerValue)
                    let result = try await nav.host.schedules.register(rule)
                    await nav.changed(.schedules, id: result.id)
                } else {
                    let run = try await nav.host.scheduler.request(workflow: workflow.ref, inputs: draft.inputs)
                    await nav.changed(.runs, id: run.id)
                }
                dismiss()
            } catch { issue = controlMessage(error) }
        }
    }
}

struct ControlInputLabel: View {
    let library: Library
    let ref: Reference
    @State private var record: Record?
    @State private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let record {
                Text(verbatim: record.content.title).font(.body.weight(.medium)).lineLimit(1)
                if let fragment = record.fragment(ref) {
                    Text(verbatim: fragment.location + " · " + fragment.quote).lineLimit(2)
                }
            } else if let issue { InlineIssue(text: issue) }
            Text(verbatim: ref.url.absoluteString).lineLimit(1).truncationMode(.middle)
                .font(.caption.monospaced()).textSelection(.enabled).foregroundStyle(.secondary)
        }
        .task(id: ref) {
            do {
                let data = try await library.read(ref)
                try Task.checkCancellation()
                record = data
            } catch is CancellationError {}
            catch { issue = controlMessage(error) }
        }
    }
}

private struct ControlInputCandidate: View {
    let entry: Excerpt
    let library: Library
    @Binding var draft: ControlInputDraft
    @State private var record: Record?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if let record {
                    Text(verbatim: record.content.title).lineLimit(1).fontWeight(.medium)
                    if let part = record.fragment(entry.ref) { Text(verbatim: part.location).foregroundStyle(.secondary) }
                } else { Text(verbatim: entry.kind) }
                Spacer()
                add(entry.ref)
            }
            Text(verbatim: String(entry.text.prefix(220))).font(.callout).lineLimit(2).foregroundStyle(.secondary)
            if let record, entry.ref.fragment == nil, !record.content.fragments.isEmpty {
                DisclosureGroup(tr("Choose Exact Excerpts")) {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(record.content.fragments, id: \.id) { part in
                            HStack {
                                Text(verbatim: part.location + " · " + String(part.quote.prefix(180))).lineLimit(2)
                                Spacer()
                                add(record.ref(part.id))
                            }
                        }
                    }.padding(.top, 6)
                }
            }
        }
        .task(id: entry.ref) { record = try? await library.read(entry.ref) }
    }

    private func add(_ pin: Reference) -> some View {
        let included = draft.inputs.contains(pin)
        return Button { draft.add(pin) } label: {
            Label(included ? tr("Added") : tr("Add"), systemImage: included ? "checkmark.circle.fill" : "plus.circle")
        }.disabled(included || draft.inputs.count >= 64).buttonStyle(.borderless)
    }
}
