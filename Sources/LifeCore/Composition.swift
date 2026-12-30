import Foundation

private struct CompositionSource: Sendable {
    let file: URL
    let library: UUID
    let retired: Set<UUID>
    var receiptChanges = [UUID: UUID]()
}

/// A fork or a merge is a new logical library. It never mutates either source.
/// The map is ordinary, restricted, backed-up data. It provides candidates, never access.
private struct OriginMap: Codable {
    static let kind = "org.lifeos.origin-map"
    let source: UUID
    var objects: Set<UUID>
    var objectChanges: [UUID: UUID]
    var versionChanges: [UUID: UUID]
    var receiptChanges: [UUID: UUID]

    func map(_ input: Reference, to library: UUID) throws -> Reference {
        guard input.library == source, objects.contains(input.object) else { throw LibraryError.invalidLink }
        return Reference(library: library, object: objectChanges[input.object] ?? input.object,
                         revision: input.revision.map { versionChanges[$0] ?? $0 }, fragment: input.fragment)
    }

    func remapObject(_ raw: String) -> String {
        guard let key = UUID(uuidString: raw), let replacement = objectChanges[key] else { return raw }
        return replacement.uuidString
    }

    /// Rewrite only typed references in known host payloads. Never rewrite user text or extension bytes.
    func structured(_ input: Any, to library: UUID) throws -> Any {
        if var object = input as? [String: Any] {
            if let raw = object["library"] as? String, UUID(uuidString: raw) == source,
               let identifier = object["object"] as? String, let old = UUID(uuidString: identifier),
               objects.contains(old) {
                object["library"] = library.uuidString
                object["object"] = remapObject(identifier)
                if let raw = object["revision"] as? String, let revision = UUID(uuidString: raw),
                    let updated = versionChanges[revision] { object["revision"] = updated.uuidString }
                return object
            }
            return try object.mapValues { try structured($0, to: library) }
        }
        if let items = input as? [Any] { return try items.map { try structured($0, to: library) } }
        return input
    }

    func remapPayload(_ data: Data, to library: UUID) throws -> Data {
        let object = try JSONSerialization.jsonObject(with: data)
        return try JSONSerialization.data(withJSONObject: structured(object, to: library),
                                          options: [.sortedKeys, .withoutEscapingSlashes])
    }

    func rewrite(_ r: Record, to library: UUID, retiredAliases: [UUID: Set<UUID>]) throws -> Record {
        let target = try map(r.ref, to: library)
        var content = r.content
        content.links = try content.links.map { try map($0, to: library) }
        if let edge = content.edge {
            content.edge = try Edge(from: map(edge.from, to: library), to: map(edge.to, to: library),
                                    kind: edge.kind, status: edge.status)
        }
        if ["run", "review", "artifact", "task", "taskDefinition"].contains(r.kind) {
            for key in ["parentID", "retryID", "lastRunID", "runID", "reviewID", "artifactID", "scheduleID"] {
                if let raw = content.fields[key] { content.fields[key] = remapObject(raw) }
            }
        }
        if ["trail", "bookmark"].contains(r.kind), let raw = content.fields["visits"] {
            let data = try remapPayload(Data(raw.utf8), to: library)
            content.fields["visits"] = String(decoding: data, as: UTF8.self)
        }
        if let data = content.payload,
           (r.kind == "selection" && content.fields["selection"] == "1") ||
            (r.kind == "canvas" && content.fields["board"] == "1") ||
            (r.kind == "task" && content.fields["task"] != nil) {
            content.payload = try remapPayload(data, to: library)
        }
        // Versioned host definitions have ordinary pinned references plus a
        // few typed, library-local identities. Node, edge, operation and
        // receipt UUIDs live inside a workflow and must never be renumbered.
        if r.schema == 1, content.fields["control"] == "1" {
            let hostKinds = ["org.lifeos.control.agent", "org.lifeos.control.workflow",
                             "org.lifeos.control.run", "org.lifeos.control.schedule"]
            if hostKinds.contains(r.kind), let payload = content.payload,
               var body = try structured(JSONSerialization.jsonObject(with: payload), to: library) as? [String: Any],
               body["version"] as? Int == 1 {
                if let id = body["id"] as? String { body["id"] = remapObject(id) }
                if let tools = body["approvedTools"] as? [String] {
                    // These are historic actor/tool pairs, never transferable permission.
                    // Their actor belongs to the library, unlike a workflow node.
                    body["approvedTools"] = tools.map { pair in
                        guard let separator = pair.firstIndex(of: "/") else { return pair }
                        return remapObject(String(pair[..<separator])) + String(pair[separator...])
                    }.sorted()
                }
                if let nodes = body["nodes"] as? [[String: Any]] {
                    body["nodes"] = nodes.map { node in
                        var value = node
                        if let id = value["agentID"] as? String { value["agentID"] = remapObject(id) }
                        return value
                    }
                }
                content.payload = try JSONSerialization.data(withJSONObject: body,
                                                             options: [.sortedKeys, .withoutEscapingSlashes])
            }
            if ["selection", "org.lifeos.control.result"].contains(r.kind),
               let id = content.fields["runID"] { content.fields["runID"] = remapObject(id) }
        }
        if r.kind == ErasureMarker.kind, let payload = content.payload, !retiredAliases.isEmpty {
            // A split transaction can have both an irreversible tombstone and
            // a receipt for its surviving versions. Never revive its aliases.
            let marker = try JSONDecoder().decode(ErasureMarker.self, from: payload)
            var requests = marker.requests
            for old in marker.requests {
                if let aliases = retiredAliases[old] { requests.formUnion(aliases) }
            }
            if requests != marker.requests {
                guard r.schema == 1 else { throw LibraryError.unsupportedVersion }
                content.payload = try LifeCore.encode(ErasureMarker(objects: marker.objects, requests: requests))
            }
        }
        if r.kind == OriginMap.kind, let payload = content.payload {
            // Flatten the inherited routing table to the new identities without touching source IDs.
            var ancestor = try JSONDecoder().decode(OriginMap.self, from: payload)
            for object in ancestor.objects {
                let existing = ancestor.objectChanges[object] ?? object
                if let changed = objectChanges[existing] { ancestor.objectChanges[object] = changed }
            }
            let inherited = ancestor.versionChanges
            for (old, current) in inherited { ancestor.versionChanges[old] = versionChanges[current] ?? current }
            for (old, current) in versionChanges where inherited[old] == nil { ancestor.versionChanges[old] = current }
            ancestor.receiptChanges = ancestor.receiptChanges.mapValues { receiptChanges[$0] ?? $0 }
            content.payload = try LifeCore.encode(ancestor)
        }
        return Record(library: library, id: target.object, kind: r.kind, space: r.space, schema: r.schema,
                      content: content, revision: versionChanges[r.revision] ?? r.revision,
                      previous: r.previous.map { versionChanges[$0] ?? $0 },
                      author: r.author, reason: r.reason, recordedMS: r.recordedMS)
    }
}

extension Library {
    /// One input forks. Multiple inputs union complete, validated archives without merging similar entities.
    /// Conflicting identities are assigned new UUIDs. The source order breaks ties, never content similarity.
    public static func compose(from archives: [URL], to output: URL) async throws -> Library {
        guard output.isFileURL, !archives.isEmpty else { throw LibraryError.invalidCommand }
        let fm = FileManager.default
        guard ["", "-wal", "-shm", "-journal"].allSatisfy({ !fm.fileExists(atPath: output.path + $0) })
        else { throw LibraryError.destinationExists }
        let tmp = output.deletingLastPathComponent().appendingPathComponent(".lifeos-compose-\(UUID())")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: tmp) }
        let result = tmp.appendingPathComponent("result.sqlite")
        let library = try Library(at: result, restoring: UUID())
        var inputs = [CompositionSource](), restrictions = [MemoryRestrictions]()
        var erased = Set<UUID>(), retired = Set<UUID>()
        for archive in archives {
            try Task.checkCancellation()
            let summary = try preview(from: archive)
            guard !summary.partial else { throw LibraryError.invalidCommand }
            // This first implementation keeps IDs in memory and stores one readable map per source.
            guard summary.versions <= 100_000 else { throw LibraryError.tooLarge }
            let path = tmp.appendingPathComponent("\(UUID()).sqlite")
            let source = try await restore(from: archive, to: path)
            guard source.id == summary.library else { throw LibraryError.corrupt }
            let snapshot = try await source.recoverySnapshot()
            erased.formUnion(snapshot.erased)
            retired.formUnion(snapshot.retired)
            restrictions.append(snapshot.policy)
            inputs.append(CompositionSource(file: path, library: source.id, retired: snapshot.retired))
        }

        // Reserve absent identities before the first insert. The later archive
        // can otherwise attach an erasure marker to a live object in an older
        // snapshot, making even a quarantine revision impossible.
        var surviving = Set<UUID>(), aliases = [UUID: [UUID: Set<UUID>]]()
        if !retired.isEmpty {
            for index in inputs.indices {
                try Task.checkCancellation()
                let input = inputs[index]
                let staged = try Library(inspecting: input.file)
                for request in try await staged.receiptIDs(in: retired) {
                    if input.retired.contains(request), surviving.insert(request).inserted { continue }
                    let key = UUID()
                    inputs[index].receiptChanges[request] = key
                    aliases[input.library, default: [:]][request, default: []].insert(key)
                }
            }
        }
        for input in inputs {
            try Task.checkCancellation()
            try await library.absorb(input, erased: erased, aliases: aliases[input.library] ?? [:])
        }
        try await library.carryForwardFromSources(restrictions)
        try await library.finishComposition()
        try Task.checkCancellation()
        return try publishStagingFile(result, to: output)
    }

    private func finishComposition() throws {
        try db.transaction(write: true) {
            _ = try db.run("INSERT INTO metadata(key,value) VALUES('restored','true')")
        }
        let report = try check()
        guard report.issueCount == 0 else { throw LibraryError.corrupt }
        try db.finishStaging()
    }

    private func receiptIDs(in requests: Set<UUID>) throws -> [UUID] {
        var result = [UUID]()
        try db.each("SELECT id FROM receipts") { row in
            guard let id = row[0].uuid else { throw LibraryError.corrupt }
            if requests.contains(id) { result.append(id) }
        }
        return result
    }

    private func absorb(_ input: CompositionSource, erased: Set<UUID>, aliases: [UUID: Set<UUID>]) throws {
        let sourceID = input.library
        let source = try Database(url: input.file, readOnly: true)
        guard try source.scalar("SELECT value FROM metadata WHERE key='partial'") == nil else {
            throw LibraryError.invalidCommand
        }
        guard let versions = try source.scalar("SELECT count(*) FROM revisions")?.int, versions <= 100_000
        else { throw LibraryError.tooLarge }
        try db.transaction(write: true) {
            var origin = OriginMap(source: sourceID, objects: [], objectChanges: [:], versionChanges: [:],
                                   receiptChanges: input.receiptChanges)
            try source.each("SELECT object,rev FROM revisions ORDER BY seq") { row in
                try Task.checkCancellation()
                guard let object = row[0].uuid, let revision = row[1].uuid else { throw LibraryError.corrupt }
                if origin.objects.insert(object).inserted,
                    try erased.contains(object) || db.scalar("SELECT 1 FROM revisions WHERE object=? LIMIT 1", [.id(object)]) != nil {
                    origin.objectChanges[object] = UUID()
                }
                if try db.scalar("SELECT 1 FROM revisions WHERE rev=?", [.id(revision)]) != nil {
                    origin.versionChanges[revision] = UUID()
                }
            }
            try source.each("SELECT hash,bytes FROM originals") { row in
                try db.run("INSERT OR IGNORE INTO originals VALUES(?,?)", row)
            }
            try source.each("SELECT snapshot,checksum FROM revisions ORDER BY seq") { row in
                try Task.checkCancellation()
                try append(origin.rewrite(Self.decode(row), to: id, retiredAliases: aliases))
            }
            try source.each("SELECT id,fingerprint,versions FROM receipts") { row in
                guard let request = row[0].uuid, let bytes = row[2].data else { throw LibraryError.corrupt }
                let refs = try JSONDecoder().decode([Reference].self, from: bytes).map { try origin.map($0, to: id) }
                let exists = try db.scalar("SELECT 1 FROM receipts WHERE id=?", [.id(request)]) != nil
                let key = origin.receiptChanges[request] ?? (exists ? UUID() : request)
                if key != request { origin.receiptChanges[request] = key }
                try db.run("INSERT INTO receipts VALUES(?,?,?)", [.id(key), row[1], .data(try encode(refs))])
            }
            let data = try encode(origin)
            let mapping = Content(title: "Library origin · \(sourceID)", fields: ["sourceLibrary": sourceID.uuidString],
                                  payload: data)
            let record = Record(library: id, id: UUID(), kind: OriginMap.kind, space: .restricted, schema: 1,
                                content: mapping, revision: UUID(), previous: nil, author: "LifeOS",
                                reason: "compose.origin", recordedMS: Int64(Date().timeIntervalSince1970 * 1000))
            try append(record)
            try db.run("INSERT INTO receipts VALUES(?,?,?)", [.id(UUID()), .text(digest(data)), .data(try encode([record.ref]))])
        }
    }

    /// Owner-only. The source identities can only tighten restored policy.
    /// No candidate from a migration table ever grants read access.
    public func recoverySourceIDs() throws -> Set<UUID> {
        guard isRecovered else { throw LibraryError.wrongLibrary }
        return try db.transaction {
            var sources: Set<UUID> = [id]
            try visitOrigins { sources.insert($0.source) }
            return sources
        }
    }

    /// Apply every exact route of an excluded identity. Distinct libraries
    /// may legitimately have identical object UUIDs and must remain separate.
    @discardableResult
    public func carryForwardFromSources(_ restrictions: [MemoryRestrictions]) throws -> Int {
        guard isRecovered else { throw LibraryError.wrongLibrary }
        var bySource = [UUID: Set<UUID>]()
        for policy in restrictions { bySource[policy.library, default: []].formUnion(policy.objects) }
        if bySource.isEmpty { return 0 }
        return try quarantineRecoveredObjects {
            var mapped = bySource.removeValue(forKey: id) ?? []
            guard !bySource.isEmpty else { return mapped }
            var unmatched = Set(bySource.keys)
            try visitOrigins { origin in
                guard let restricted = bySource[origin.source] else { return }
                unmatched.remove(origin.source)
                for key in origin.objects.intersection(restricted) {
                    mapped.insert(origin.objectChanges[key] ?? key)
                }
            }
            guard unmatched.isEmpty else { throw LibraryError.wrongLibrary }
            return mapped
        }
    }

    private func visitOrigins(_ visit: (OriginMap) throws -> Void) throws {
        // Policy must not rely on a derived index. Read the latest immutable
        // records, just as memoryRestrictions does for owner exclusions.
        try db.each("""
            SELECT snapshot,checksum FROM revisions r
            WHERE instr(snapshot, '"org.lifeos.origin-map"')
            AND r.seq=(SELECT max(p.seq) FROM revisions p WHERE p.object=r.object)
            """) { row in
            try Task.checkCancellation()
            let record = try Self.decode(row)
            guard record.kind == OriginMap.kind else { return }
            guard record.schema == 1 else { throw LibraryError.unsupportedVersion }
            guard record.space == .restricted, let data = record.content.payload else { throw LibraryError.corrupt }
            let origin = try JSONDecoder().decode(OriginMap.self, from: data)
            guard record.content.fields["sourceLibrary"] == origin.source.uuidString,
                  origin.source != id else { throw LibraryError.corrupt }
            try visit(origin)
        }
    }

    /// Owner-only. Requires confirmation by the caller even if only one match exists.
    public func migrationCandidates(for old: Reference) throws -> [Reference] {
        try db.transaction {
            if old.library == id { return (try? fetch(old)) != nil ? [old] : [] }
            var result: [Reference] = []
            try db.each("""
                SELECT snapshot,checksum FROM heads h JOIN revisions r ON r.rev=h.rev
                WHERE h.hidden=0 AND h.kind=? ORDER BY h.seq
                """, [.text(OriginMap.kind)]) { row in
                let record = try Self.decode(row)
                guard record.space == .restricted, record.schema == 1, let payload = record.content.payload,
                    record.content.fields["sourceLibrary"] == old.library.uuidString else { return }
                let origin = try JSONDecoder().decode(OriginMap.self, from: payload)
                guard let ref = try? origin.map(old, to: id), (try? fetch(ref)) != nil,
                      !result.contains(ref) else { return }
                result.append(ref)
            }
            return result
        }
    }
}
