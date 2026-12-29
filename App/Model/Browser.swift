import Foundation
import LifeCore

enum InspectorPane: String, Codable, CaseIterable, Identifiable, Sendable {
    case source, outgoing, incoming, versions, verification
    var id: String { rawValue }
    var title: String {
        switch self {
        case .source: tr("Source")
        case .outgoing: tr("Related")
        case .incoming: tr("Cited By")
        case .versions: tr("Versions")
        case .verification: tr("Verification")
        }
    }
}

enum TimeScale: String, Codable, CaseIterable, Identifiable, Sendable {
    case year, month, day
    var id: String { rawValue }
    var title: String {
        switch self {
        case .year: tr("Year")
        case .month: tr("Month")
        case .day: tr("Day")
        }
    }

    func bucket(_ date: Date) -> String {
        switch self {
        case .year: date.formatted(.dateTime.year())
        case .month: date.formatted(.dateTime.year().month(.wide))
        case .day: date.formatted(date: .long, time: .omitted)
        }
    }
}

struct WindowContext: Codable, Sendable {
    var copy: UUID?
    var destination = Destination.overview
    var search = ""
    var kind: String?
    var inspector = false
    var pane = InspectorPane.source
    var recordedTime = false
    var timeScale = TimeScale.month
    var historicalCutoff: Date?
    var validOn: Date?
    var navigation = NavigationTrail()
    var basket = CollectionState()
    var listSelection = Set<Reference>()
    var atlas: AtlasState?
    var boardDrafts: [Reference: BoardLayout] = [:]

    var showsOverview: Bool { browsing == .overview && listSelection.isEmpty }
    var canNavigateBack: Bool { navigation.canBack || showsOverview && navigation.current != nil }
    var focus: Reference? {
        if browsing == .control { return nil }
        if browsing.isSpatial {
            guard let current = navigation.current, listSelection.contains(current.ref) else { return nil }
            return current.ref
        }
        return showsOverview ? nil : navigation.current?.ref
    }
    var browsing: Destination { search.isEmpty ? destination : .library }

    mutating func navigate(to ref: Reference, reason: String, as newDestination: Destination? = nil) {
        if let newDestination {
            destination = newDestination
            search = ""
            kind = nil
        }
        let visit = Visit(ref: ref, view: destination.rawValue, reason: reason,
                          filter: search, inspector: inspector)
        if navigation.current?.ref != ref || navigation.current?.view != visit.view
            || navigation.current?.filter != search {
            navigation.push(visit)
        }
        listSelection = [ref]
    }

    mutating func restore(_ visit: Visit) {
        destination = Destination(rawValue: visit.view) ?? .library
        search = visit.filter
        inspector = visit.inspector
        listSelection = [visit.ref]
        kind = nil
    }

    mutating func rememberPosition(scroll: Double? = nil, zoom: Double? = nil) {
        guard var item = navigation.current else { return }
        if let scroll, scroll.isFinite { item.scroll = max(0, scroll) }
        if let zoom, zoom.isFinite { item.zoom = min(8, max(0.1, zoom)) }
        item.inspector = inspector
        navigation.update(item)
    }
}

struct BrowserQuery: Equatable, Sendable {
    let copy: UUID?
    let generation: Int
    let section: Destination
    let search: String
    let kind: String?
    let occurred: Bool
    let snapshot: TimeQuery?

    init(_ context: WindowContext, generation: Int) {
        copy = context.copy
        self.generation = generation
        section = context.browsing
        search = context.search
        if section == .agents, let chosen = context.kind, ["task", "taskDefinition"].contains(chosen) {
            kind = chosen
        } else { kind = section.kind ?? context.kind }
        occurred = section == .timeline && !context.recordedTime
        if section == .timeline && (context.historicalCutoff != nil || context.validOn != nil) {
            snapshot = TimeQuery(
                recordedThroughMS: context.historicalCutoff.map { Int64(($0.timeIntervalSince1970 * 1_000).rounded()) },
                validAtMS: context.validOn.map { Int64(($0.timeIntervalSince1970 * 1_000).rounded()) },
                kind: kind
            )
        } else { snapshot = nil }
    }

    func page(from store: Library, offset: Int = 0, limit: Int = 50) async throws -> BrowserPage {
        try Task.checkCancellation()
        let rows: [BrowserRow]
        if search.isEmpty && snapshot == nil {
            let records = try await store.list(kind: kind, timeline: occurred, limit: limit + 1, offset: offset)
            rows = records.map { BrowserRow($0) }
        } else {
            let hits: [Excerpt]
            if let snapshot {
                hits = try await store.timeSlice(snapshot, limit: limit + 1, offset: offset)
            } else {
                hits = try await store.search(search, as: .owner, kind: kind, limit: limit + 1, offset: offset)
            }
            var projected: [BrowserRow] = []
            var previous: Record?
            for hit in hits {
                try Task.checkCancellation()
                let record: Record
                if let cached = previous, cached.revision == hit.ref.revision {
                    record = cached
                } else {
                    record = try await store.read(hit.ref)
                    previous = record
                }
                projected.append(BrowserRow(record, ref: hit.ref, match: search))
            }
            rows = projected
        }
        return BrowserPage(rows: Array(rows.prefix(limit)),
                           next: rows.count > limit ? offset + limit : nil)
    }
}

struct BrowserPage: Sendable {
    var rows: [BrowserRow] = []
    var next: Int?
}

struct BrowserRow: Identifiable, Equatable, Sendable {
    let id: Reference
    let title: String
    let snippet: String
    let kind: String
    let space: Space
    let location: String?
    let occurred: Date?
    let recorded: Date
    let status: String?

    init(_ record: Record, ref: Reference? = nil, match: String = "") {
        let ref = ref ?? record.ref
        let part = record.fragment(ref)
        self.id = ref
        title = record.content.title
        kind = record.kind
        space = record.space
        location = part?.location
        occurred = record.content.occurredMS?.instant
        recorded = record.recordedMS.instant
        status = record.content.fields["state"]
        let text = part?.quote ?? record.content.text
        var start = text.startIndex
        if !match.isEmpty, let found = text.range(of: match, options: [.caseInsensitive]) {
            start = text.index(found.lowerBound, offsetBy: -20, limitedBy: text.startIndex) ?? text.startIndex
        }
        let sample = text[start...].prefix(120).replacingOccurrences(of: "\n", with: " ")
        snippet = (start == text.startIndex ? "" : "…") + sample
    }
}

struct ReferenceLabel: Sendable, Equatable {
    let title: String
    let subtitle: String
    let symbol: String
    let accessible: Bool

    init(_ record: Record, ref: Reference) {
        let fragment = record.fragment(ref)
        title = fragment?.quote ?? record.content.title
        subtitle = [fragment?.location, fragment == nil ? Kind.name(record.kind) : record.content.title]
            .compactMap { $0 }.joined(separator: " · ")
        symbol = Kind.symbol(record.kind)
        accessible = true
    }

    init(unavailable: Error) {
        title = tr("Unavailable")
        subtitle = userMessage(unavailable)
        symbol = "exclamationmark.triangle"
        accessible = false
    }
}
