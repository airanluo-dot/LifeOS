import Foundation

public struct MemoryRestrictions: Sendable {
    public let library: UUID
    public let objects: Set<UUID>
}

extension Library {
    /// Only the owner can read the list; never send it to a model or a plug-in.
    public func memoryRestrictions() throws -> MemoryRestrictions {
        try db.transaction {
            var restricted = Set(try erasureMarkers().flatMap(\.objects))
            try db.each("""
                SELECT snapshot,checksum FROM revisions r
                WHERE (instr(snapshot, '"memory"') OR instr(snapshot, '"deleted"'))
                AND r.seq=(SELECT max(p.seq) FROM revisions p WHERE p.object=r.object)
                """) { row in
                let item = try Self.decode(row)
                if item.content.excluded { restricted.insert(item.id) }
            }
            return MemoryRestrictions(library: id, objects: restricted)
        }
    }

    /// Only tightens policy. The operation appends versions in the restored copy, never in a source.
    @discardableResult
    public func carryForward(_ restrictions: [MemoryRestrictions]) throws -> Int {
        guard isRecovered, restrictions.allSatisfy({ $0.library == id }) else { throw LibraryError.wrongLibrary }
        var changes = [Change]()
        let identifiers = Set(restrictions.flatMap(\.objects))
        for object in identifiers.sorted(by: { $0.uuidString < $1.uuidString }) {
            let current: Record
            do { current = try fetch(Reference(library: id, object: object)) }
            catch LibraryError.unavailable { continue }
            if current.content.excluded || current.space == .restricted { continue }
            var protected = current.content
            protected.fields["memory"] = "quarantined"
            changes.append(.revise(base: current.ref, content: protected))
        }
        if changes.isEmpty { return 0 }
        return try commit(changes, reason: "privacy.preserveLocalExclusions").count
    }
}
