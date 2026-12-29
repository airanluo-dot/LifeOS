import LifeAgent
import LifeCore
import SwiftUI

struct ControlRunFinder: View {
    let nav: ControlNavigator
    @Environment(\.dismiss) private var dismiss
    @State private var query = ControlRunFilter()
    @State private var selected: UUID?
    @State private var rows = [ControlRunFilter.Match]()
    @State private var displayed: Request?
    @State private var loading = false
    @FocusState private var focused: Bool

    private struct Request: Equatable {
        let query: ControlRunFilter
        let revisions: [Reference]
    }

    var body: some View {
        let request = Request(query: query, revisions: nav.host.runs.map(\.ref))
        let current = request == displayed
        VStack(alignment: .leading, spacing: 12) {
            Text(tr("Find a Run")).font(.title2.bold())
            HStack {
                TextField(tr("Name, step, model, tool, error code or ID"), text: $query.text)
                    .focused($focused).accessibilityIdentifier("control.findText")
                Picker(tr("Run status"), selection: $query.state) {
                    Text(tr("All statuses")).tag(nil as RunState?)
                    ForEach(RunState.allCases, id: \.self) { state in
                        Text(verbatim: state.title).tag(Optional(state))
                    }
                }.labelsHidden().frame(maxWidth: 180).accessibilityIdentifier("control.findState")
            }
            HStack {
                Text(fmt("%lld matches in %lld loaded runs", rows.count, nav.host.runs.count))
                    .foregroundStyle(.secondary).font(.callout)
                    .accessibilityIdentifier("control.matchCount")
                Spacer()
                if !current || loading { ProgressView().controlSize(.small) }
                if nav.host.hasEarlier {
                    Button(tr("Load Earlier Runs")) {
                        loading = true
                        Task {
                            await nav.host.earlier()
                            loading = false
                        }
                    }.disabled(loading)
                }
            }
            List(selection: $selected) {
                ForEach(rows) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(verbatim: item.name).font(.headline).lineLimit(1)
                            Spacer()
                            Text(verbatim: item.state.title)
                        }
                        if let field = item.matchedField {
                            Text(verbatim: field).font(.callout).lineLimit(2)
                        }
                        HStack {
                            Text(controlDate(item.recordedMS), format: .dateTime.year().month().day().hour().minute().second())
                            Spacer()
                            Text(verbatim: String(item.id.uuidString.prefix(8))).monospaced()
                        }.font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                    .tag(item.id)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("control.runMatch." + item.id.uuidString)
                }
            }
            .overlay {
                if current && rows.isEmpty {
                    ContentUnavailableView(tr("No matching runs"), systemImage: "magnifyingglass")
                }
            }
            .accessibilityIdentifier("control.runMatches")
            HStack {
                Button(tr("Clear Filters")) { query = ControlRunFilter(); focused = true }
                    .disabled(query == ControlRunFilter())
                    .accessibilityIdentifier("control.clearRunFilters")
                Spacer()
                Button(tr("Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(tr("Open Run")) {
                    guard current, let id = selected, rows.contains(where: { $0.id == id }) else { return }
                    dismiss()
                    nav.openRun(id)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!current || !rows.contains { $0.id == selected })
                .accessibilityIdentifier("control.openMatch")
            }
        }
        .padding(18)
        .frame(minWidth: 542, idealWidth: 652, minHeight: 346, idealHeight: 504)
        .onAppear { focused = true }
        .task(id: request) {
            let runs = nav.host.runs
            let filter = request.query
            let job = Task.detached(priority: .userInitiated) { try filter.apply(to: runs) }
            let found = await withTaskCancellationHandler {
                try? await job.value
            } onCancel: { job.cancel() }
            guard let found, !Task.isCancelled else { return }
            rows = found
            if !found.contains(where: { $0.id == selected }) { selected = nil }
            displayed = request
        }
    }
}
