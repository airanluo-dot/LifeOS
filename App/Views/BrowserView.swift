import LifeAgent
import LifeCore
import SwiftUI

struct BrowserView: View {
    @Bindable var workspace: Workspace
    let session: OpenLibrary
    @State private var page = BrowserPage()
    @State private var loadedQuery: BrowserQuery?
    @State private var issue: String?
    @State private var loading = false
    @State private var timeFilterOpen = false

    private var query: BrowserQuery { workspace.query }
    private var chosen: [Reference] { workspace.localOrder.filter(workspace.context.listSelection.contains) }

    private var localSelection: Binding<Set<Reference>> {
        Binding(get: { workspace.context.listSelection }, set: { newValue in
            workspace.context.listSelection = newValue
            if newValue.count == 1, let ref = newValue.first,
               ref != workspace.focus || workspace.context.navigation.current?.view != workspace.context.destination.rawValue {
                workspace.open(ref, reason: query.section.title)
            }
        })
    }

    var body: some View {
        VStack(spacing: 0) {
            controls
            Divider()
            ScrollViewReader { proxy in
                List(selection: localSelection) {
                    if query.section == .timeline {
                        ForEach(buckets, id: \.id) { bucket in
                            Section(bucket.title) { rows(bucket.rows) }
                        }
                    } else {
                        rows(page.rows)
                    }
                    if let issue {
                        Label(issue, systemImage: "exclamationmark.triangle")
                            .font(.callout).foregroundStyle(.secondary)
                        Button(tr("Try Again")) { Task { await fetch(query) } }
                    } else if loading {
                        ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                    } else if let offset = page.next {
                        Button(tr("Load more")) { Task { await fetch(query, offset: offset) } }
                            .accessibilityIdentifier("browser.more")
                    }
                }
                .listStyle(.inset)
                .overlay {
                    if !loading && issue == nil && page.rows.isEmpty {
                        empty
                    }
                }
                .onChange(of: workspace.focus) { _, ref in
                    if let ref, page.rows.contains(where: { $0.id == ref }) { proxy.scrollTo(ref) }
                }
                .onChange(of: loadedQuery) { _, _ in
                    if let ref = workspace.focus, page.rows.contains(where: { $0.id == ref }) {
                        proxy.scrollTo(ref)
                    }
                }
                .onKeyPress(.space) {
                    guard chosen.count == 1 else { return .ignored }
                    workspace.previewRequest = UUID()
                    return .handled
                }
            }
            if chosen.count > 1 {
                Divider()
                Button {
                    workspace.collect(chosen)
                } label: {
                    Label(fmt("Collect %lld items", chosen.count), systemImage: "rectangle.stack.badge.plus")
                }.padding(10)
            }
        }
        .task(id: query) { await fetch(query) }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(query.search.isEmpty ? query.section.title : tr("Search Results")).font(.headline)
                Spacer()
                if let search = try? SavedSearch(query: query.search, kind: query.kind) {
                    Button { workspace.prompt = Prompt(.saveQuery(search)) } label: {
                        Label(tr("Save Search"), systemImage: "bookmark.badge.plus")
                    }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help(tr("Save Search"))
                    .disabled(!workspace.canSwitch)
                }
                if query.section.kind == nil {
                    Menu {
                        Picker(tr("Type"), selection: $workspace.context.kind) {
                            Text(tr("All Types")).tag(String?.none)
                            ForEach(Kind.filters, id: \.self) { kind in
                                Text(Kind.name(kind)).tag(Optional(kind))
                            }
                        }
                        .pickerStyle(.inline)
                    } label: {
                        Label(tr("Filter by type"),
                              systemImage: query.kind == nil ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                    }
                    .labelStyle(.iconOnly).menuStyle(.borderlessButton).fixedSize()
                    .help(tr("Filter by type"))
                }
            }
            if let kind = workspace.context.kind, query.section != .agents {
                Button { workspace.context.kind = nil } label: {
                    Label(Kind.name(kind), systemImage: "xmark.circle")
                }.buttonStyle(.borderless).font(.caption)
            }
            if query.section == .timeline {
                Picker(tr("Time scale"), selection: $workspace.context.timeScale) {
                    ForEach(TimeScale.allCases) { scale in Text(scale.title).tag(scale) }
                }
                .labelsHidden().pickerStyle(.segmented)
                Picker(tr("Time basis"), selection: $workspace.context.recordedTime) {
                    Text(tr("Event time")).tag(false)
                    Text(tr("Recorded time")).tag(true)
                }
                .labelsHidden()
                Button {
                    timeFilterOpen = true
                } label: {
                    Label(query.snapshot == nil ? tr("As of a Date…") : tr("Historical Filter On"),
                          systemImage: "clock.arrow.circlepath")
                }
                .controlSize(.small)
                .popover(isPresented: $timeFilterOpen) { timeFilters }
            }
            if query.section == .agents {
                ReviewControls(workspace: workspace, session: session)
            }
        }
        .padding(14)
    }

    private var timeFilters: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(tr("Historical filters")).font(.headline)
            optionalDate(tr("Known by"), date: $workspace.context.historicalCutoff)
            optionalDate(tr("Valid on"), date: $workspace.context.validOn)
            Text(tr("Choose when information was known and when it applied. Search uses the current library."))
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Button(tr("Clear filters")) {
                    workspace.context.historicalCutoff = nil
                    workspace.context.validOn = nil
                }
                Spacer()
                Button(tr("Done")) { timeFilterOpen = false }.keyboardShortcut(.defaultAction)
            }
        }.padding(16).frame(width: 350)
    }

    private func optionalDate(_ title: String, date: Binding<Date?>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(title, isOn: Binding(get: { date.wrappedValue != nil }, set: { enabled in
                date.wrappedValue = enabled ? .now : nil
            }))
            if let current = date.wrappedValue {
                DatePicker(title, selection: Binding(get: { date.wrappedValue ?? current },
                                                     set: { date.wrappedValue = $0 })).labelsHidden()
            }
        }
    }

    private func rows(_ items: [BrowserRow]) -> some View {
        ForEach(items) { item in
            BrowserCell(item: item, occurred: query.occurred)
                .tag(item.id)
                .contextMenu {
                    if chosen.count > 1, chosen.contains(item.id) {
                        Button(fmt("Collect %lld items", chosen.count)) { workspace.collect(chosen) }
                        Divider()
                    }
                    ReferenceActions(workspace: workspace, ref: item.id)
                }
        }
    }

    private var empty: some View {
        ContentUnavailableView {
            Label(query.search.isEmpty ? tr("No items") : tr("No results"),
                  systemImage: query.search.isEmpty ? query.section.symbol : "magnifyingglass")
        } description: {
            if !query.search.isEmpty {
                Text(tr("Try another phrase or clear the filter."))
            } else if query.section == .agents {
                Text(tr("Collect excerpts, then choose Review Evidence."))
            } else if query.section == .reports || query.section == .reviews {
                Text(tr("Completed reviews will appear here."))
            } else if query.section == .bookmarks || query.section == .selections || query.section == .trails {
                Text(tr("Save a location, selection or trail as you explore."))
            }
        } actions: {
            if !query.search.isEmpty || query.snapshot != nil || query.kind != nil && query.section.kind == nil {
                Button(tr("Clear filters")) {
                    workspace.context.kind = nil
                    workspace.context.search = ""
                    workspace.context.historicalCutoff = nil
                    workspace.context.validOn = nil
                }
            } else if let kind = query.section.kind, Kind.writable.contains(kind) {
                Button(tr("Create…")) { workspace.prompt = Prompt(.edit(nil, kind)) }
            } else if query.section.kind == nil {
                Button(tr("Import Files…")) { workspace.chooseImport() }
            }
        }
    }

    private struct Bucket: Identifiable {
        let id: String
        let title: String
        var rows: [BrowserRow]
    }

    private var buckets: [Bucket] {
        let scale = workspace.context.timeScale
        var result: [Bucket] = []
        var unknown: [BrowserRow] = []
        let ordered = query.occurred ? page.rows.sorted {
            ($0.occurred ?? .distantPast) > ($1.occurred ?? .distantPast)
        } : page.rows.sorted { $0.recorded > $1.recorded }
        for row in ordered {
            let date = query.occurred ? row.occurred : row.recorded
            guard let date else { unknown.append(row); continue }
            let title = scale.bucket(date)
            if result.last?.title == title {
                result[result.count - 1].rows.append(row)
            } else {
                result.append(Bucket(id: title, title: title, rows: [row]))
            }
        }
        if !unknown.isEmpty { result.append(Bucket(id: "unknown", title: tr("Date unknown"), rows: unknown)) }
        return result
    }

    private func fetch(_ requested: BrowserQuery, offset: Int = 0) async {
        guard requested == query else { return }
        if offset > 0 && (loading || loadedQuery != requested) { return }
        loading = true
        issue = nil
        if offset == 0 { page = BrowserPage(); workspace.localOrder = [] }
        defer { if requested == query { loading = false } }
        do {
            if !requested.search.isEmpty && offset == 0 { try await Task.sleep(for: .milliseconds(165)) }
            let fetched = try await requested.page(from: session.store, offset: offset)
            try Task.checkCancellation()
            guard requested == query else { return }
            if offset == 0 {
                page = fetched
            } else {
                let existing = Set(page.rows.map(\.id))
                page.rows += fetched.rows.filter { !existing.contains($0.id) }
                page.next = fetched.next
            }
            workspace.localOrder = requested.section == .timeline
                ? buckets.flatMap { $0.rows.map(\.id) } : page.rows.map(\.id)
            loadedQuery = requested
        } catch is CancellationError { }
        catch { if requested == query { issue = userMessage(error) } }
    }
}

private struct BrowserCell: View {
    let item: BrowserRow
    let occurred: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: Kind.symbol(item.kind))
                .font(.title3).frame(width: 21).foregroundStyle(.secondary)
                .accessibilityLabel(Kind.name(item.kind))
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Text(verbatim: item.title).font(.body.weight(.medium)).lineLimit(2)
                    if item.space == .restricted {
                        Image(systemName: "lock.fill").font(.caption)
                            .accessibilityLabel(tr("Private"))
                    }
                }
                if !item.snippet.isEmpty {
                    Text(verbatim: item.snippet).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                }
                HStack(spacing: 6) {
                    if let location = item.location {
                        Text(verbatim: location).monospacedDigit()
                    } else if let raw = item.status, let status = RunState(rawValue: raw) {
                        Text(status.title)
                    } else {
                        Text(Kind.name(item.kind))
                    }
                    Spacer(minLength: 2)
                    if let date = occurred ? item.occurred : item.recorded {
                        Text(date.formatted(date: .abbreviated, time: .omitted))
                    }
                }
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
