import Foundation

public struct RelationProjection: Sendable, Equatable, Codable {
    public let ref: Reference
    public let edge: Edge
}

extension Library {
    static func normalized(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping.lowercased().replacingOccurrences(of: "\0", with: " ")
    }

    /// CJK searches often use just one or two characters, shorter than an FTS trigram.
    /// Candidate tokens only narrow the scan. The exact normalized substring still decides a hit.
    static func glyphs(_ normalized: String) -> String {
        var values = Set<UInt32>()
        for scalar in normalized.unicodeScalars {
            switch scalar.value {
            case 0x2e80...0x9fff, 0xac00...0xd7af, 0xf900...0xfaff, 0x20000...0x323af:
                values.insert(scalar.value)
            default: continue
            }
        }
        return values.sorted().map { "u" + String($0, radix: 16) }.joined(separator: " ")
    }

    func index(_ record: Record, sequence: Int64) throws {
        let object = Value.id(record.id)
        let c = record.content
        if record.previous != nil {
            try db.run("DELETE FROM terms WHERE rowid IN (SELECT id FROM docs WHERE object=?)", [object])
            try db.run("DELETE FROM glyphs WHERE rowid IN (SELECT id FROM docs WHERE object=?)", [object])
            try db.run("DELETE FROM docs WHERE object=?", [object])
            try db.run("DELETE FROM edges WHERE object=?", [object])
            try db.run("DELETE FROM dependencies WHERE source=?", [object])
        }
        try db.run("INSERT OR REPLACE INTO heads VALUES (?,?,?,?,?,?,?)", [
            object, .id(record.revision), .text(record.kind), .text(record.space.rawValue), .int(sequence),
            .int(c.occurredMS ?? record.recordedMS), .int(c.deleted ? 1 : 0)
        ])
        guard !c.deleted else { return }
        if let edge = c.edge {
            try db.run("INSERT INTO edges VALUES (?,?,?,?)",
                       [object, .id(edge.from.object), .id(edge.to.object), .text(edge.kind)])
        }
        for link in c.links {
            try db.run("INSERT OR IGNORE INTO dependencies(source,target,fragment) VALUES(?,?,?)",
                       [object, .id(link.object), .text(link.fragment?.uuidString ?? "")])
        }
        func add(_ body: String, _ fragment: UUID? = nil) throws {
            let text = Self.normalized(body)
            let normalized = Value.text(text)
            try db.run("INSERT INTO docs(object,fragment,body) VALUES (?,?,?)",
                       [object, .id(fragment), normalized])
            try db.run("INSERT INTO terms(rowid,body) VALUES (last_insert_rowid(),?)", [normalized])
            let tokens = Self.glyphs(text)
            if !tokens.isEmpty {
                try db.run("INSERT INTO glyphs(rowid,tokens) VALUES (last_insert_rowid(),?)", [.text(tokens)])
            }
        }
        try add(c.title + "\n" + c.text)
        for fragment in c.fragments { try add(fragment.quote, fragment.id) }
    }

    public func rebuild() throws {
        try db.transaction(write: true) { try rebuildInTransaction() }
    }

    func rebuildInTransaction() throws {
            try db.script("""
                DELETE FROM heads; DELETE FROM dependencies; DELETE FROM edges;
                DELETE FROM terms; DELETE FROM glyphs; DELETE FROM docs;
                """)
            try db.each("""
                SELECT snapshot,checksum,seq FROM revisions r
                WHERE seq=(SELECT max(seq) FROM revisions WHERE object=r.object) ORDER BY seq
                """) { row in
                guard let seq = row[2].int else { throw LibraryError.corrupt }
                try index(Self.decode(row), sequence: seq)
            }
    }

    static let derivations: Set<String> = [
        "derivedFrom", "uses", "summarizes", "transcribes", "translationOf", "excerptOf", "generatedFrom"
    ]

    /// Current provenance is directional. "cites" and "topic" alone do not imply a copy.
    func derivationSources(of object: UUID, visit: (UUID, Reference) throws -> Void) throws {
        let kinds = Self.derivations.sorted()
        let slots = Array(repeating: "?", count: kinds.count).joined(separator: ",")
        try db.each("""
            SELECT r.snapshot,r.checksum FROM edges e
            JOIN heads h ON e.object=h.object JOIN revisions r ON h.rev=r.rev
            WHERE e.src=? AND e.kind IN (\(slots))
            """, [.id(object)] + kinds.map(Value.text)) { row in
            let record = try Self.decode(row)
            guard let edge = record.content.edge, edge.from.object == object,
                Self.derivations.contains(edge.kind) else { throw LibraryError.corrupt }
            try visit(record.id, edge.to)
        }
    }

    /// Both historical restrictions and later exclusions apply. Derived content inherits source restrictions.
    func eligible(_ record: Record, spaces: Set<Space>? = nil) throws -> Bool {
        var pending = [record.ref], scheduled: Set<UUID> = [record.revision]
        while let ref = pending.popLast() {
            let next = ref == record.ref ? record : try fetch(ref)
            if next.space == .restricted || next.content.excluded || spaces?.contains(next.space) == false { return false }
            let live = try fetch(next.ref.latest)
            if live.content.excluded || live.space == .restricted { return false }
            // Containment is an owner-side placement, never a grant to read the children.
            var targets = next.kind == "folder" ? [] : next.content.targets
            try derivationSources(of: next.id) { _, target in targets.append(target) }
            for target in targets {
                guard let revision = target.revision else { throw LibraryError.corrupt }
                if scheduled.insert(revision).inserted { pending.append(target) }
            }
        }
        return true
    }

    func project(_ ref: Reference, as access: Access, spaces: Set<Space>? = nil) throws -> Excerpt {
        let record: Record
        switch access {
        case .owner: record = try fetch(ref)
        case let .selection(allowed):
            guard ref.revision != nil, allowed.contains(ref), let visible = try? fetch(ref),
                visible.kind != "folder", (try? eligible(visible, spaces: spaces)) == true else { throw LibraryError.unavailable }
            record = visible
        }
        if record.content.deleted { throw LibraryError.deleted }
        if let part = ref.fragment {
            guard let fragment = record.content.fragments.first(where: { $0.id == part }) else {
                throw LibraryError.invalidAnchor
            }
            return Excerpt(ref: record.ref(part), text: fragment.quote, kind: record.kind)
        }
        return Excerpt(ref: record.ref, text: record.content.text, kind: record.kind)
    }

    public func excerpt(_ ref: Reference, as access: Access) throws -> Excerpt {
        try db.transaction { try project(ref, as: access) }
    }

    public func resolve(_ ref: Reference, as access: Access = .owner) -> Resolution {
        do {
            return try db.transaction {
                let result = try project(ref, as: access)
                // Restricted callers cannot learn about unapproved newer versions or attachment state.
                guard case .owner = access else { return .exact(result) }
                let record = try fetch(ref)
                if let hash = record.content.original,
                    try db.scalar("SELECT 1 FROM originals WHERE hash=?", [.text(hash)]) == nil { return .offline }
                let current = try fetch(ref.latest)
                if current.content.deleted { return .deleted }
                return current.revision == result.ref.revision ? .exact(result) : .historical(result)
            }
        } catch LibraryError.wrongLibrary { return .wrongLibrary }
        catch LibraryError.deleted { return .deleted }
        catch LibraryError.unavailable {
            if case .owner = access, ref.library == id,
               (try? erasureMarkers().contains(where: { $0.objects.contains(ref.object) })) == true { return .deleted }
            return .unavailable
        }
        catch { return .invalid }
    }

    func bounds(_ limit: Int, _ offset: Int) throws {
        guard (1...1000).contains(limit), offset >= 0 else { throw LibraryError.invalidRange }
    }

    public func list(kind: String? = nil, timeline: Bool = false, limit: Int = 50, offset: Int = 0) throws -> [Record] {
        try bounds(limit, offset)
        var sql = "SELECT snapshot,checksum FROM heads h JOIN revisions r ON h.rev=r.rev WHERE hidden=0"
        var args = [Value]()
        if let kind { sql += " AND h.kind=?"; args.append(.text(kind)) }
        sql += timeline ? " ORDER BY h.occurred DESC,h.object DESC" : " ORDER BY h.seq DESC"
        return try db.run(sql + " LIMIT ? OFFSET ?", args + [.int(Int64(limit)), .int(Int64(offset))]).map(Self.decode)
    }

    public func search(_ query: String, as access: Access = .owner, kind: String? = nil,
                       limit: Int = 50, offset: Int = 0) throws -> [Excerpt] {
        try bounds(limit, offset)
        let needle = Self.normalized(query)
        guard needle.utf8.count <= 4096 else { throw LibraryError.invalidRange }
        return try db.transaction {
            if case .selection(let allowed) = access {
                // No global candidates, title hits, suggestion counts or timing from the unrestricted index.
                var seen = Set<Reference>(), result = [Excerpt]()
                var skip = offset
                for ref in allowed where seen.insert(ref).inserted {
                    try Task.checkCancellation()
                    guard let hit = try? project(ref, as: access), kind == nil || hit.kind == kind,
                        needle.isEmpty || Self.normalized(hit.text).contains(needle) else { continue }
                    if skip > 0 { skip -= 1; continue }
                    result.append(hit)
                    if result.count == limit { break }
                }
                return result
            }
            if needle.isEmpty {
                return try list(kind: kind, limit: limit, offset: offset).map {
                    Excerpt(ref: $0.ref, text: $0.content.text, kind: $0.kind)
                }
            }
            // Revisions and their fragment rows are appended together, in canonical sequence
            // order (also during rebuild). Scan the posting list backwards and stop at the page
            // boundary. Sorting all matching IDs by the joined head would defeat LIMIT.
            let glyphs = Self.glyphs(needle)
            let source: String?
            if needle.unicodeScalars.count >= 3 { source = "terms" }
            else if !glyphs.isEmpty, try db.scalar("PRAGMA user_version")?.int == 3 { source = "glyphs" }
            else { source = nil }
            var sql = "SELECT d.object,h.rev,d.fragment FROM "
            var args = [Value]()
            var order = "d.id"
            if let source {
                sql += "\(source) CROSS JOIN docs d ON d.id=\(source).rowid CROSS JOIN heads h ON d.object=h.object"
                sql += " WHERE \(source) MATCH ?"
                args.append(.text(source == "glyphs" ? glyphs : "\"" + needle.replacingOccurrences(of: "\"", with: "\"\"") + "\""))
                order = source + ".rowid"
            } else { sql += "docs d CROSS JOIN heads h ON d.object=h.object WHERE 1" }
            sql += " AND instr(d.body,?)>0 AND h.hidden=0"
            args.append(.text(needle))
            if let kind { sql += " AND h.kind=?"; args.append(.text(kind)) }
            sql += " ORDER BY \(order) DESC LIMIT ? OFFSET ?"
            return try db.run(sql, args + [.int(Int64(limit)), .int(Int64(offset))]).map { row in
                guard let object = row[0].uuid, let rev = row[1].uuid else { throw LibraryError.corrupt }
                return try project(Reference(library: id, object: object, revision: rev, fragment: row[2].uuid), as: .owner)
            }
        }
    }

    public func neighbors(_ ref: Reference) throws -> [Record] {
        try db.transaction {
            _ = try project(ref, as: .owner)
            return try adjacent(ref, as: .owner)
        }
    }

    public func neighbors(_ ref: Reference, as access: Access) throws -> [RelationProjection] {
        try db.transaction {
            _ = try project(ref, as: access)
            return try adjacent(ref, as: access).map { record in
                guard let edge = record.content.edge else { throw LibraryError.corrupt }
                return RelationProjection(ref: record.ref, edge: edge)
            }
        }
    }

    func authorizedRelation(_ link: Reference, grants: [Reference]) throws -> Record? {
        try Task.checkCancellation()
        guard link.fragment == nil, link.revision != nil, grants.contains(link),
              let relation = try? fetch(link), let edge = relation.content.edge,
              relation.content.targets.allSatisfy(grants.contains),
              (try? eligible(relation)) == true,
              (try? project(edge.from, as: .selection(grants))) != nil,
              (try? project(edge.to, as: .selection(grants))) != nil
        else { return nil }
        return relation
    }

    func adjacent(_ ref: Reference, as access: Access, exactVersion: Bool = true) throws -> [Record] {
        let candidates: [Record]
        if case .selection(let allowed) = access {
            candidates = try allowed.compactMap { try authorizedRelation($0, grants: allowed) }
        } else {
            candidates = try db.run("""
                SELECT r.snapshot,r.checksum FROM edges e JOIN heads h ON e.object=h.object JOIN revisions r ON h.rev=r.rev
                WHERE e.src=? OR e.dst=? ORDER BY e.object
                """, [.id(ref.object), .id(ref.object)]).map(Self.decode)
        }
        return candidates.filter { relation in
            guard let edge = relation.content.edge else { return false }
            return [edge.from, edge.to].contains { endpoint in
                endpoint.object == ref.object && (ref.fragment == nil || endpoint.fragment == ref.fragment)
                    && (!exactVersion || ref.revision == nil || endpoint.revision == ref.revision)
            }
        }
    }
}
