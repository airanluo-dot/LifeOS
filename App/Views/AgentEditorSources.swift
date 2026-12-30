import LifeAgent
import LifeCore
import SwiftUI

struct AgentEditorSources: View {
    @Binding var draft: AgentDraft
    let library: Library
    @State private var choosing = false
    @State private var widen = false
    @State private var failure: String?

    private var pins: [Reference] { draft.value.allowed ?? draft.value.memory }

    var body: some View {
        Section {
            ForEach(Space.allCases.filter { $0 != .restricted }, id: \.self) { space in
                Toggle(space.title, isOn: Binding(
                    get: { draft.value.environment.spaces.contains(space) },
                    set: { enabled in
                        if enabled && !draft.value.environment.spaces.contains(space) {
                            draft.value.environment.spaces.append(space)
                        }
                        if !enabled { draft.value.environment.spaces.removeAll { $0 == space } }
                    }
                ))
                .accessibilityIdentifier("agent.space.\(space.rawValue)")
            }
        } header: {
            Text(tr("Allowed spaces"))
        } footer: {
            Text(tr("Private, excluded and quarantined sources remain unavailable. Each run requires a separate selection and approval."))
        }
        Section {
            Toggle(tr("Limit this agent to the pinned list"), isOn: Binding(
                get: { draft.limited },
                set: { limited in
                    if limited { draft.limitSelection(true) } else { widen = true }
                }
            ))
            .accessibilityIdentifier("agent.limitSelection")
            .confirmationDialog(tr("Allow other sources at run approval?"), isPresented: $widen,
                                titleVisibility: .visible) {
                Button(tr("Use the Approved Run Selection")) { draft.limitSelection(false) }
                Button(tr("Cancel"), role: .cancel) {}
            } message: {
                Text(tr("Only remembered pins stay in this list. Other sources in allowed spaces can be reviewed for each run."))
            }
            if draft.limited && pins.isEmpty {
                Label(tr("An empty pinned list blocks all sources."), systemImage: "lock")
                    .font(.callout)
            }
            ForEach(pins, id: \.self) { ref in
                AgentPinRow(ref: ref, library: library, spaces: draft.value.environment.spaces)
                HStack {
                    if draft.limited {
                        Toggle(tr("Remember for every run"), isOn: Binding(
                            get: { draft.value.memory.contains(ref) },
                            set: { draft.remember(ref, enabled: $0) }
                        ))
                        .accessibilityIdentifier("agent.remember")
                    }
                    Spacer()
                    Button(tr("Remove from List")) { draft.remove(ref) }
                        .accessibilityIdentifier("agent.removePin")
                        .help(tr("Remove this pin from the agent and its memory. The source is kept."))
                }
            }
            if let failure { InlineIssue(text: failure) }
            Button(draft.limited ? tr("Add Pinned Source…") : tr("Add to Memory…"), systemImage: "plus") {
                failure = nil
                choosing = true
            }
            .disabled(pins.count >= 64 || draft.value.environment.spaces.isEmpty)
            .accessibilityIdentifier("agent.addPin")
            .sheet(isPresented: $choosing) {
                AgentPinPicker(library: library, spaces: draft.value.environment.spaces,
                               existing: Set(pins), limited: draft.limited) { ref in
                    do { try draft.add(ref, library: library.id, remember: !draft.limited) }
                    catch { failure = tr("Check allowed spaces and pinned sources.") }
                }
            }
        } header: {
            Text(fmt("Pinned sources · %lld of 64", pins.count))
        } footer: {
            Text(draft.limited
                 ? tr("Only these exact versions and excerpts are eligible. Remembered items join each request before approval.")
                 : tr("The run selection can use any approved item in allowed spaces. Remembered pins are added for review every time."))
        }
    }
}

private struct AgentPinRow: View {
    let ref: Reference
    let library: Library
    let spaces: [Space]
    @State private var item: AgentPinCandidate?
    @State private var unavailable = false

    var body: some View {
        Group {
            if let item {
                AgentPinDescription(item: item)
            } else if unavailable {
                Label(tr("Pin unavailable. Check access or remove it."), systemImage: "exclamationmark.triangle")
            } else {
                ProgressView().controlSize(.small).accessibilityLabel(tr("Loading…"))
            }
        }
        .help(ref.url.absoluteString)
        .accessibilityIdentifier("agent.pin")
        .task(id: spaces) {
            item = nil
            unavailable = false
            let row = try? await AgentPinCandidate.resolve(ref, library: library, spaces: spaces)
            guard !Task.isCancelled else { return }
            item = row
            unavailable = row == nil
        }
    }
}

private struct AgentPinDescription: View {
    let item: AgentPinCandidate

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(verbatim: item.title).font(.headline).lineLimit(1)
                if item.historical { Label(tr("Historical version"), systemImage: "clock.arrow.circlepath") }
            }
            Text(verbatim: item.details).font(.caption).foregroundStyle(.secondary)
            Text(verbatim: String(item.text.prefix(160))).lineLimit(2)
        }
        .accessibilityElement(children: .combine)
        .padding(.vertical, 3)
    }
}

private struct AgentPinPicker: View {
    let library: Library
    let spaces: [Space]
    let existing: Set<Reference>
    let limited: Bool
    let choose: @MainActor (Reference) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var rows = [AgentPinCandidate]()
    @State private var selection: Reference?
    @State private var offset = 0
    @State private var next: Int?
    @State private var issue: String?
    @State private var loading = false
    @State private var request = UUID()

    private var selected: AgentPinCandidate? { rows.first { $0.id == selection } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(limited ? tr("Add Pinned Source") : tr("Add to Memory")).font(.title2.weight(.semibold))
            TextField(tr("Search text or paste a fixed LifeOS link"), text: $query)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .accessibilityIdentifier("agent.pinSearch")
                .onChange(of: query) { _, _ in
                    rows = []
                    selection = nil
                    offset = 0
                    next = nil
                    request = UUID()
                }
            List(rows, selection: $selection) { row in
                AgentPinDescription(item: row)
                    .accessibilityIdentifier("agent.candidate")
                    .tag(row.id)
                    .disabled(existing.contains(row.id))
            }
            .listStyle(.inset)
            .frame(minHeight: 150, idealHeight: 225)
            .accessibilityIdentifier("agent.candidates")
            if let selected {
                ScrollView {
                    Text(verbatim: selected.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(height: 80)
                Text(verbatim: selected.id.url.absoluteString)
                    .font(.caption.monospaced())
                    .textSelection(.enabled).lineLimit(2).truncationMode(.middle)
                    .help(selected.id.url.absoluteString)
            }
            if let issue {
                InlineIssue(text: issue)
            } else if !loading && rows.isEmpty {
                Text(tr("No eligible text on this page. Try a different query or a fixed excerpt link."))
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                if loading { ProgressView().controlSize(.small) }
                if let next {
                    Button(tr("Load More")) { offset = next; request = UUID() }
                        .disabled(loading)
                }
                Spacer()
                Button(tr("Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(limited ? tr("Add Pinned Source") : tr("Add to Memory")) {
                    guard let selected, !existing.contains(selected.id) else { return }
                    choose(selected.id)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(loading || selected == nil || selection.map(existing.contains) == true)
                .accessibilityIdentifier("agent.pinConfirm")
            }
        }
        .padding(20)
        .frame(minWidth: 460, idealWidth: 570, minHeight: 350, idealHeight: 490)
        .task(id: request) { await load(request) }
    }

    private func load(_ ticket: UUID) async {
        loading = true
        issue = nil
        defer { if ticket == request { loading = false } }
        do {
            if !query.isEmpty && offset == 0 { try await Task.sleep(for: .milliseconds(225)) }
            let page = try await AgentPinCandidate.page(query: query, library: library, spaces: spaces, offset: offset)
            guard !Task.isCancelled, ticket == request else { return }
            var seen = Set(rows.map(\.id))
            rows += page.rows.filter { seen.insert($0.id).inserted }
            next = page.next
        } catch {
            if !Task.isCancelled && ticket == request {
                issue = tr("Use an accessible fixed version from this library. Latest links cannot be pinned.")
                next = nil
            }
        }
    }
}
