import Foundation

/// Deliberate, library-local erasure only. External backups and physical media are outside this contract.
public struct TrashPlan: Sendable, Equatable {
    public let library: UUID
    public let snapshot: Int64
    public let items: [Reference]
    public let blockers: [Reference]
    public let revisions: Int
    public let removableOriginals: Int
    public let sharedOriginals: Int
    public let request: UUID
    let storeInstance: UUID
}

struct ErasureMarker: Codable {
    static let kind = "org.lifeos.erasure"
    let objects: Set<UUID>
    let requests: Set<UUID>
}

extension Library {
    /// Restricted marks contain no source text, names or original digests.
    func erasureMarkers() throws -> [ErasureMarker] {
        var result: [ErasureMarker] = []
        try db.each("""
            SELECT r.snapshot,r.checksum FROM heads h JOIN revisions r ON h.rev=r.rev
            WHERE h.hidden=1 AND h.kind=?
            """, [.text(ErasureMarker.kind)]) { row in
            let record = try Self.decode(row)
            guard record.space == .restricted, let data = record.content.payload else { throw LibraryError.corrupt }
            result.append(try JSONDecoder().decode(ErasureMarker.self, from: data))
        }
        return result
    }

    @discardableResult
    public func setTrashed(_ ref: Reference, _ trashed: Bool, request: UUID = UUID()) throws -> Record {
        guard ref.fragment == nil, ref.revision != nil else { throw LibraryError.invalidReference }
        let record = try fetch(ref)
        guard !["approval", ErasureMarker.kind, "org.lifeos.origin-map"].contains(record.kind),
              record.content.deleted != trashed else { throw LibraryError.invalidCommand }
        if record.kind == "run" || record.kind == "task" {
            guard ["completed", "cancelled", "failed", "partial"].contains(record.content.fields["state"])
            else { throw LibraryError.locked }
        }
        var content = record.content
        content.fields["deleted"] = trashed ? "true" : nil
        return try commit([.revise(base: ref, content: content)], reason: trashed ? "trash.move" : "trash.restore",
                          request: request)[0]
    }

    public func trash(limit: Int = 100, offset: Int = 0) throws -> [Record] {
        try bounds(limit, offset)
        return try db.run("""
            SELECT r.snapshot,r.checksum FROM heads h JOIN revisions r ON h.rev=r.rev
            WHERE h.hidden=1 AND h.kind<>? ORDER BY h.seq DESC LIMIT ? OFFSET ?
            """, [.text(ErasureMarker.kind), .int(Int64(limit)), .int(Int64(offset))]).map(Self.decode)
    }

    public func previewEmptyTrash() throws -> TrashPlan {
        try db.transaction { try plan(request: UUID()) }
    }

    private func plan(request: UUID) throws -> TrashPlan {
        var items = [Reference](), blocked = Set<UUID>(), originals = Set<String>()
        try db.each("""
            SELECT r.snapshot,r.checksum FROM heads h JOIN revisions r ON r.rev=h.rev
            WHERE h.hidden=1 AND h.kind<>? ORDER BY h.seq DESC
            """, [.text(ErasureMarker.kind)]) { row in
            let record = try Self.decode(row)
            guard record.content.deleted, try fetch(record.ref.latest).revision == record.revision,
                !["approval", ErasureMarker.kind, "org.lifeos.origin-map"].contains(record.kind),
                record.content.fields["locked"] != "true" else { throw LibraryError.locked }
            items.append(record.ref)
        }
        let ids = Set(items.map(\.object))
        var revisions = 0
        if !ids.isEmpty {
            try db.each("SELECT snapshot,checksum FROM revisions ORDER BY seq") { row in
                let record = try Self.decode(row)
                if ids.contains(record.id) {
                    revisions += 1
                    if let hash = record.content.original { originals.insert(hash) }
                    if let edge = record.content.edge, Self.derivations.contains(edge.kind),
                       ids.contains(edge.to.object), !ids.contains(edge.from.object) { blocked.insert(edge.from.object) }
                } else {
                    let links = try record.archiveTargets()
                    if links.contains(where: { ids.contains($0.object) }) { blocked.insert(record.id) }
                    if ["run", "review", "artifact", "task", "taskDefinition"].contains(record.kind) {
                        for key in ["runID", "reviewID", "artifactID", "parentID", "retryID", "lastRunID", "scheduleID"] {
                            if let raw = record.content.fields[key], let id = UUID(uuidString: raw), ids.contains(id) {
                                blocked.insert(record.id)
                            }
                        }
                    }
                }
            }
        }
        var shared = 0
        for hash in originals {
            if try db.run("SELECT DISTINCT object FROM revisions WHERE original=?", [.text(hash)])
                .contains(where: { $0[0].uuid.map { !ids.contains($0) } ?? true }) { shared += 1 }
        }
        let blockers = try blocked.sorted { $0.uuidString < $1.uuidString }.map {
            try fetch(Reference(library: id, object: $0)).ref
        }
        return TrashPlan(library: id, snapshot: try db.scalar("SELECT max(seq) FROM revisions")?.int ?? 0,
                         items: items, blockers: blockers, revisions: revisions, removableOriginals: originals.count - shared,
                         sharedOriginals: shared, request: request, storeInstance: instance)
    }

    /// The user must review the plan and explicitly include every dependent item in Trash.
    /// Never cascade into an object that wasn't separately moved there.
    public func emptyTrash(confirming approved: TrashPlan) throws {
        guard approved.library == id, approved.storeInstance == instance, !approved.items.isEmpty,
              approved.blockers.isEmpty else { throw LibraryError.invalidCommand }
        try db.script("PRAGMA secure_delete=ON")
        try db.transaction(write: true) {
            if try db.scalar("SELECT 1 FROM receipts WHERE id=?", [.id(approved.request)]) != nil { return }
            guard try plan(request: approved.request) == approved else { throw LibraryError.conflict }
            let ids = Set(approved.items.map(\.object))
            var touched: [(UUID, [Reference])] = []
            try db.each("SELECT id,versions FROM receipts") { row in
                guard let key = row[0].uuid, let data = row[1].data else { throw LibraryError.corrupt }
                let versions = try JSONDecoder().decode([Reference].self, from: data)
                let keep = versions.filter { !ids.contains($0.object) }
                if keep.count != versions.count { touched.append((key, keep)) }
            }
            let marker = ErasureMarker(objects: ids, requests: Set(touched.map(\.0)))
            let payload = try encode(marker)
            let record = Record(library: id, id: UUID(), kind: ErasureMarker.kind, space: .restricted, schema: 1,
                content: Content(title: "Erasure", fields: ["deleted": "true"], payload: payload),
                revision: UUID(), previous: nil, author: "user", reason: "trash.empty",
                recordedMS: Int64(Date().timeIntervalSince1970 * 1000))
            // Insert first to preserve the high-water mark even if the last data revisions are removed.
            try append(record)
            try db.run("INSERT INTO receipts VALUES(?,?,?)",
                       [.id(approved.request), .text(digest(payload)), .data(try encode([record.ref]))])
            for (key, keep) in touched {
                if keep.isEmpty { try db.run("DELETE FROM receipts WHERE id=?", [.id(key)]) }
                else { try db.run("UPDATE receipts SET versions=? WHERE id=?", [.data(try encode(keep)), .id(key)]) }
            }
            var removedOriginals = Set<String>()
            for object in ids {
                try db.each("SELECT original FROM revisions WHERE object=? AND original IS NOT NULL", [.id(object)]) {
                    if let hash = $0[0].text { removedOriginals.insert(hash) }
                }
                try db.run("DELETE FROM heads WHERE object=?", [.id(object)])
                try db.run("DELETE FROM revisions WHERE object=?", [.id(object)])
            }
            for hash in removedOriginals {
                try db.run("DELETE FROM originals WHERE hash=? AND NOT EXISTS (SELECT 1 FROM revisions WHERE original=?)",
                           [.text(hash), .text(hash)])
            }
            try rebuildInTransaction()
            let report = try check()
            guard report.issueCount == 0 else { throw LibraryError.corrupt }
        }
        explorations.removeAll()
        // A busy external reader can retain an old WAL snapshot. Do not misreport a second erase as necessary.
        _ = try? db.run("PRAGMA wal_checkpoint(TRUNCATE)")
    }
}
