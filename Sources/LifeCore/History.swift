import Foundation

/// A descending page of immutable revisions. The continuation is the first
/// object revision not yet returned. It carries no authority or database offset.
public struct RevisionPage<Item: Sendable>: Sendable {
    public let items: [Item]
    public let next: Reference?

    public func map<Value: Sendable>(_ transform: (Item) throws -> Value) rethrows -> RevisionPage<Value> {
        RevisionPage<Value>(items: try items.map(transform), next: next)
    }
}

extension Library {
    /// Owner-only, inclusive of the supplied version. A latest reference is
    /// resolved in this read transaction. Later appends cannot move a cursor.
    /// Unlike history(_:), a pinned old version never selects newer revisions.
    public func historyPage(_ ref: Reference, limit: Int = 20) throws -> RevisionPage<Record> {
        try bounds(limit, 0)
        guard ref.library == id else { throw LibraryError.wrongLibrary }
        guard ref.revision != nil || ref.fragment == nil else { throw LibraryError.invalidReference }
        return try db.transaction {
            let start: Int64
            if let revision = ref.revision {
                guard let seq = try db.scalar("SELECT seq FROM revisions WHERE rev=? AND object=?",
                                              [.id(revision), .id(ref.object)])?.int else {
                    throw LibraryError.unavailable
                }
                start = seq
            } else { start = .max }

            // The history index bounds the read. Ask for lengths and one
            // continuation first, so a page of large payloads does not
            // allocate every snapshot before enforcing the byte ceiling.
            let candidates = try db.run("""
                SELECT rev,length(snapshot) FROM revisions
                WHERE object=? AND seq<=? ORDER BY seq DESC LIMIT ?
                """, [.id(ref.object), .int(start), .int(Int64(limit + 1))])
            guard !candidates.isEmpty else { throw LibraryError.unavailable }
            var records = [Record](), bytes: Int64 = 0
            for row in candidates {
                guard let revision = row[0].uuid, let size = row[1].int, (1...33_554_432).contains(size)
                else { throw LibraryError.corrupt }
                if let prior = records.last, prior.previous != revision { throw LibraryError.corrupt }
                let cursor = Reference(library: id, object: ref.object, revision: revision)
                if records.count == limit || (!records.isEmpty && bytes + size > 8_388_608) {
                    return RevisionPage(items: records, next: cursor)
                }
                // Validate the initial fragment on the exact anchor. Earlier
                // object versions may legitimately predate that fragment.
                let record = try fetch(records.isEmpty ? ref : cursor)
                guard record.ref == cursor else { throw LibraryError.corrupt }
                records.append(record)
                bytes += size
            }
            guard records.last?.previous == nil else { throw LibraryError.corrupt }
            return RevisionPage(items: records, next: nil)
        }
    }
}

/// Recorded time is the local observation boundary. Valid time describes the world.
/// Intervals are half-open and in UTC milliseconds, retaining original precision in Content.
public struct TimeQuery: Sendable, Equatable {
    public let recordedThroughMS: Int64?
    public let validAtMS: Int64?
    public let occurred: Range<Int64>?
    public let kind: String?
    public let space: Space?

    public init(recordedThroughMS: Int64? = nil, validAtMS: Int64? = nil,
                occurred: Range<Int64>? = nil, kind: String? = nil, space: Space? = nil) {
        self.recordedThroughMS = recordedThroughMS
        self.validAtMS = validAtMS
        self.occurred = occurred
        self.kind = kind
        self.space = space
    }

    func matches(_ record: Record) -> Bool {
        let c = record.content
        if c.deleted || (kind != nil && kind != record.kind) || (space != nil && space != record.space) {
            return false
        }
        if let time = recordedThroughMS, record.recordedMS > time || (c.knownMS ?? record.recordedMS) > time {
            return false
        }
        if let time = validAtMS {
            if let start = c.validFromMS, time < start { return false }
            if let end = c.validUntilMS, time >= end { return false }
        }
        if let occurred {
            guard let center = c.occurredMS, !occurred.isEmpty else { return false }
            let width = c.uncertaintyMS ?? 0
            let lower = center.subtractingReportingOverflow(width)
            let upper = center.addingReportingOverflow(width)
            if !lower.overflow && lower.partialValue >= occurred.upperBound { return false }
            if !upper.overflow && upper.partialValue < occurred.lowerBound { return false }
        }
        return true
    }
}

public struct RevisionDifference: Sendable, Codable, Equatable {
    public let before: Reference
    public let after: Reference
    public let titleChanged: Bool
    public let textChanged: Bool
    public let originalChanged: Bool
    public let relationChanged: Bool
    public let linksChanged: Bool
    public let datesChanged: Bool
    public let fieldsChanged: [String]
    public let payloadChanged: Bool
    public let added: [UUID]
    public let removed: [UUID]
    public let changed: [UUID]
    public let reordered: Bool
}

extension Library {
    /// A pinned selection can be filtered, never retargeted to an unapproved historical revision.
    public func timeSlice(_ query: TimeQuery, as access: Access = .owner,
                          limit: Int = 50, offset: Int = 0) throws -> [Excerpt] {
        try bounds(limit, offset)
        return try db.transaction {
            if case .selection(let refs) = access {
                // Selection grants contain text only. Date, validity and space predicates would be metadata oracles.
                guard query.recordedThroughMS == nil, query.validAtMS == nil, query.occurred == nil, query.space == nil
                else { throw LibraryError.unavailable }
                var seen = Set<Reference>()
                return Array(refs.compactMap { ref -> Excerpt? in
                    guard seen.insert(ref).inserted, let item = try? project(ref, as: access),
                        query.kind == nil || query.kind == item.kind else { return nil }
                    return item
                }.dropFirst(offset).prefix(limit))
            }
            var results: [Excerpt] = []
            var skipped = 0, last = Int64.max
            var seen = Set<UUID>()
            while results.count < limit {
                var sql = "SELECT r.snapshot,r.checksum,r.seq FROM revisions r WHERE r.seq<?"
                var args: [Value] = [.int(last)]
                if let time = query.recordedThroughMS {
                    sql += " AND r.at<=?"
                    args.append(.int(time))
                } else {
                    sql += " AND r.rev=(SELECT rev FROM heads h WHERE h.object=r.object)"
                }
                let rows = try db.run(sql + " ORDER BY r.seq DESC LIMIT 128", args)
                for row in rows {
                    guard let sequence = row[2].int else { throw LibraryError.corrupt }
                    last = sequence
                    let item = try Self.decode(row)
                    if let cutoff = query.recordedThroughMS {
                        if (item.content.knownMS ?? item.recordedMS) > cutoff { continue }
                        guard seen.insert(item.id).inserted else { continue }
                    }
                    if !query.matches(item) { continue }
                    if skipped < offset { skipped += 1; continue }
                    results.append(Excerpt(ref: item.ref, text: item.content.text, kind: item.kind))
                    if results.count == limit { break }
                }
                if rows.count < 128 { break }
            }
            return results
        }
    }

    public func compare(_ old: Reference, _ new: Reference) throws -> RevisionDifference {
        guard old.object == new.object, old.fragment == nil, new.fragment == nil else {
            throw LibraryError.invalidReference
        }
        return try db.transaction {
            let a = try fetch(old), b = try fetch(new)
            let left = a.content, right = b.content
            var prior = [UUID: Fragment](), current = [UUID: Fragment]()
            for f in left.fragments { prior[f.id] = f }
            for f in right.fragments { current[f.id] = f }
            func materiallyChanged(_ id: UUID) -> Bool {
                guard let original = prior[id], let replacement = current[id] else { return false }
                if case let .text(block, _, length, prefix, suffix) = original.anchor,
                   case let .text(other, _, count, before, after) = replacement.anchor {
                    // Moving a stable block alone is a location update, not a new source statement.
                    return block != other || length != count || !prefix.utf8.elementsEqual(before.utf8)
                        || !suffix.utf8.elementsEqual(after.utf8) || !original.quote.utf8.elementsEqual(replacement.quote.utf8)
                }
                return original != replacement
            }
            let lOrder = left.fragments.map(\.id), rOrder = right.fragments.map(\.id)
            let common = Set(prior.keys).intersection(current.keys)
            let dates = [left.occurredMS, left.validFromMS, left.validUntilMS, left.knownMS, left.uncertaintyMS]
            let updated = [right.occurredMS, right.validFromMS, right.validUntilMS, right.knownMS, right.uncertaintyMS]
            return RevisionDifference(
                before: a.ref, after: b.ref, titleChanged: left.title != right.title,
                textChanged: !left.text.utf8.elementsEqual(right.text.utf8), originalChanged: left.original != right.original,
                relationChanged: left.edge != right.edge, linksChanged: left.links != right.links,
                datesChanged: dates != updated || left.precision != right.precision || left.timeZone != right.timeZone,
                fieldsChanged: Set(left.fields.keys).union(right.fields.keys).filter { left.fields[$0] != right.fields[$0] }.sorted(),
                payloadChanged: left.payload != right.payload, added: rOrder.filter { prior[$0] == nil },
                removed: lOrder.filter { current[$0] == nil }, changed: rOrder.filter(materiallyChanged),
                reordered: lOrder.filter(common.contains) != rOrder.filter(common.contains)
            )
        }
    }

    /// Whole-object dependencies and direct links to modified or removed fragments need review.
    /// A mere change in display order does not invalidate an unchanged fragment.
    public func affectedByRevision(_ new: Reference) throws -> [Reference] {
        try db.transaction { try affectedInSnapshot(new) }
    }

    private func affectedInSnapshot(_ new: Reference) throws -> [Reference] {
        let record = try fetch(new)
        guard let previous = record.previous else { return [] }
        let old = Reference(library: id, object: record.id, revision: previous)
        let diff = try compare(old, record.ref)
        if diff.originalChanged || diff.fieldsChanged.contains("deleted") || diff.fieldsChanged.contains("memory") {
            return try impacted(by: old)
        }
        var result = [Reference](), seen = Set<UUID>()
        for fragment in diff.changed + diff.removed {
            let source = Reference(library: id, object: record.id, revision: previous, fragment: fragment)
            for ref in try impacted(by: source) where seen.insert(ref.object).inserted { result.append(ref) }
        }
        var direct = try linked(old, matchVersion: false).filter {
            Self.outputKinds.contains($0.kind) && $0.content.links.contains { $0.object == old.object && $0.fragment == nil }
        }.map(\.ref)
        for edge in try adjacent(old, as: .owner, exactVersion: false).compactMap(\.content.edge)
            where Self.dependencyKinds.contains(edge.kind) && edge.to.object == old.object && edge.to.fragment == nil {
            direct.append(try fetch(edge.from.latest).ref)
        }
        for ref in direct where seen.insert(ref.object).inserted {
            result.append(ref)
            for other in try impacted(by: ref) where other.object != old.object && seen.insert(other.object).inserted {
                result.append(other)
            }
        }
        return result
    }
}
