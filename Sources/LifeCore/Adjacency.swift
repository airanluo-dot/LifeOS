import Foundation

/// A host-only cursor. It is deliberately not serializable or transferable to a different library instance.
public struct RelationCursor: Sendable {
    fileprivate let instance: UUID
    fileprivate let sequence: Int64
    fileprivate let ref: Reference
    fileprivate let direction: GraphQuery.Direction
    fileprivate let after: String
}

public struct RelationPage: Sendable {
    public let items: [Record]
    public let next: RelationCursor?
}

extension Library {
    /// Scan ordered B-trees instead of loading a hub's entire set of relations and sorting in memory.
    /// Filtering out other versions may return an empty page with a non-nil continuation.
    public func relationPage(for ref: Reference, direction: GraphQuery.Direction = .either,
                             cursor: RelationCursor? = nil, limit: Int = 50) throws -> RelationPage {
        try bounds(limit, 0)
        return try db.transaction {
            _ = try project(ref, as: .owner)
            let sequence = try db.scalar("SELECT max(seq) FROM revisions")?.int ?? 0
            if let cursor {
                guard cursor.instance == instance, cursor.ref == ref, cursor.direction == direction,
                      cursor.sequence == sequence else { throw LibraryError.staleCursor }
            }
            var after = cursor?.after ?? ""
            var result: [Record] = []
            var scanned = 0
            let cap = max(256, limit * 4)
            while result.count < limit {
                let count = min(50, limit + 1)
                var parts: [String] = []
                var args = [Value]()
                for column in ["src", "dst"] {
                    if column == "src" && direction == .incoming { continue }
                    if column == "dst" && direction == .outgoing { continue }
                    parts.append("SELECT object FROM edges WHERE \(column)=? AND object>?")
                    args += [.id(ref.object), .text(after)]
                }
                let sql = parts.joined(separator: " UNION ALL ") + " ORDER BY object LIMIT ?"
                let rows = try db.run(sql, args + [.int(Int64(count))])
                for (i, row) in rows.enumerated() {
                    guard let object = row[0].uuid else { throw LibraryError.corrupt }
                    let key = object.uuidString
                    if key == after { continue } // a self-loop appeared in both indexes
                    let record = try fetch(Reference(library: id, object: object))
                    guard let edge = record.content.edge else { throw LibraryError.corrupt }
                    after = key
                    scanned += 1
                    func matches(_ endpoint: Reference) -> Bool {
                        endpoint.object == ref.object && (ref.fragment == nil || ref.fragment == endpoint.fragment)
                            && (ref.revision == nil || ref.revision == endpoint.revision)
                    }
                    if (direction != .incoming && matches(edge.from)) || (direction != .outgoing && matches(edge.to)) {
                        result.append(record)
                    }
                    if result.count == limit || scanned >= cap {
                        let done = rows.count < count && i == rows.count - 1
                        return RelationPage(items: result, next: done ? nil : RelationCursor(
                            instance: instance, sequence: sequence, ref: ref, direction: direction, after: after))
                    }
                }
                if rows.count < count { break }
            }
            return RelationPage(items: result, next: nil)
        }
    }
}
