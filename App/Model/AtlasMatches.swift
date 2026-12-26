import Foundation
import LifeCore
import Observation

/// A cursor is an offset into one immutable ordering and lives only while the
/// query is open. It never becomes a stored identity, reference, or authorization.
enum AtlasMatchSource: Sendable {
    case hierarchy([AtlasItem])
    case timeline(Chronology, reversed: Bool)

    struct Page: Sendable {
        let rows: [AtlasItem]
        let next: Int?
    }

    func page(matching text: String, from offset: Int) throws -> Page {
        func collect<C: RandomAccessCollection>(_ input: C) throws -> Page where C.Element == AtlasItem {
            try Task.checkCancellation()
            var rows = [AtlasItem]()
            rows.reserveCapacity(100)
            guard offset >= 0 && offset < input.count else { return Page(rows: [], next: nil) }
            for position in offset..<input.count {
                if position.isMultiple(of: 128) { try Task.checkCancellation() }
                let item = input[input.index(input.startIndex, offsetBy: position)]
                if !text.isEmpty && !item.title.localizedCaseInsensitiveContains(text) { continue }
                if rows.count == 100 { return Page(rows: rows, next: position) }
                rows.append(item)
            }
            return Page(rows: rows, next: nil)
        }
        switch self {
        case .hierarchy(let rows): return try collect(rows)
        case .timeline(let axis, let reversed):
            return reversed ? try collect(axis.items.reversed()) : try collect(axis.items)
        }
    }
}

@MainActor @Observable
final class AtlasMatches {
    private(set) var rows = [AtlasItem]()
    private(set) var searching = true
    private var next: Int?
    var canContinue: Bool { next != nil && !searching }
    @ObservationIgnored private var source: AtlasMatchSource?
    @ObservationIgnored private var query = ""
    @ObservationIgnored private var token = UUID()
    @ObservationIgnored private var pending: Task<AtlasMatchSource.Page, Error>?

    func restart(in source: AtlasMatchSource, matching text: String) async {
        cancel()
        self.source = source
        query = text
        rows = []
        await read(from: 0)
    }

    func advance() async {
        guard !searching, let next else { return }
        await read(from: next)
    }

    func cancel() {
        token = UUID()
        pending?.cancel()
        pending = nil
        source = nil
        next = nil
        searching = false
    }

    private func read(from offset: Int) async {
        guard let source else { return }
        let current = token, text = query
        searching = true
        let job = Task.detached(priority: .userInitiated) {
            try source.page(matching: text, from: offset)
        }
        pending = job
        let page = try? await withTaskCancellationHandler(operation: { try await job.value },
                                                          onCancel: { job.cancel() })
        guard token == current else { return }
        pending = nil
        searching = false
        if let page, !Task.isCancelled {
            rows.append(contentsOf: page.rows)
            next = page.next
        }
    }
}
