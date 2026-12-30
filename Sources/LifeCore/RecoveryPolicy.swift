import Foundation

public struct MemoryRestrictions: Sendable {
    public let library: UUID
    public let objects: Set<UUID>
}

extension Library {
    /// Only the owner can read the list; never send it to a model or a plug-in.
    public func memoryRestrictions() throws -> MemoryRestrictions {
        try recoverySnapshot().policy
    }

    /// Closed managed copies can have damaged derived indexes. Discover
    /// deletion markers and exclusions from the same immutable snapshot.
    func recoverySnapshot() throws -> (policy: MemoryRestrictions, erased: Set<UUID>, retired: Set<UUID>) {
        try db.transaction {
            var restricted = Set<UUID>(), erased = Set<UUID>(), retired = Set<UUID>()
            try db.each("""
                SELECT snapshot,checksum FROM revisions r
                WHERE (instr(snapshot, '"memory"') OR instr(snapshot, '"deleted"')
                       OR instr(snapshot, '"org.lifeos.erasure"'))
                AND r.seq=(SELECT max(p.seq) FROM revisions p WHERE p.object=r.object)
                """) { row in
                try Task.checkCancellation()
                let item = try Self.decode(row)
                if item.content.excluded { restricted.insert(item.id) }
                if item.kind == ErasureMarker.kind {
                    guard item.schema == 1 else { throw LibraryError.unsupportedVersion }
                    guard item.space == .restricted, item.content.deleted, let bytes = item.content.payload
                    else { throw LibraryError.corrupt }
                    let marker = try JSONDecoder().decode(ErasureMarker.self, from: bytes)
                    erased.formUnion(marker.objects)
                    retired.formUnion(marker.requests)
                }
            }
            restricted.formUnion(erased)
            return (MemoryRestrictions(library: id, objects: restricted), erased, retired)
        }
    }

    /// Only tightens policy. The operation appends versions in the restored copy, never in a source.
    @discardableResult
    public func carryForward(_ restrictions: [MemoryRestrictions]) throws -> Int {
        guard isRecovered, restrictions.allSatisfy({ $0.library == id }) else { throw LibraryError.wrongLibrary }
        return try carryForwardFromSources(restrictions)
    }
}
