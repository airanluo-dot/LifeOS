import Foundation

/// A saved query contains no authority and no cached results. It can be reopened under a new grant.
public struct SavedSearch: Codable, Equatable, Sendable {
    public let query: String
    public let kind: String?

    public init(query: String, kind: String? = nil) throws {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              query.utf8.count <= 4_096, (kind?.utf8.count ?? 0) <= 160 else { throw LibraryError.invalidRange }
        self.query = query
        self.kind = kind
    }

    public init(bookmark: Record) throws {
        guard bookmark.kind == "bookmark", bookmark.content.fields["savedSearch"] == "1",
              let data = bookmark.content.payload else { throw LibraryError.invalidCommand }
        let parsed = try JSONDecoder().decode(Self.self, from: data)
        try self.init(query: parsed.query, kind: parsed.kind)
    }

    public func bookmark(title: String) throws -> Change {
        .create(kind: "bookmark", content: Content(title: title, fields: ["savedSearch": "1"],
                                                 payload: try LifeCore.encode(self)))
    }
}

public struct QuerySnapshot: Sendable, Equatable {
    public let results: [Excerpt]
    public let hasMore: Bool

    /// Never hide truncation in a selection. A user can explicitly choose a subset in the browser.
    public func frozen() throws -> CollectionState {
        guard !hasMore else { throw LibraryError.tooLarge }
        var result = CollectionState()
        result.combine(results.map(\.ref), using: .union)
        return result
    }
}

extension Library {
    public func evaluate(_ definition: SavedSearch, as access: Access, maximum: Int = 64) throws -> QuerySnapshot {
        guard (1...999).contains(maximum) else { throw LibraryError.invalidRange }
        let hits = try search(definition.query, as: access, kind: definition.kind, limit: maximum + 1)
        return QuerySnapshot(results: Array(hits.prefix(maximum)), hasMore: hits.count > maximum)
    }
}
