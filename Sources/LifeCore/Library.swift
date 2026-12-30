import Foundation

/// A trusted, local, single-library host. Untrusted providers are passed Excerpts, never Library.
public actor Library {
    public nonisolated let id: UUID
    public nonisolated let isRecovered: Bool
    /// Local database marker: deliberately excluded from portable archives.
    /// It supplements the host's physical-file identity; neither is a secret.
    public nonisolated let credentialCopyMarker: UUID?
    let db: Database
    let instance = UUID()
    var explorations: [UUID: Exploration] = [:]

    /// Inspect without initializing, migrating or attempting to fix the input store.
    public init(inspecting file: URL) throws {
        let store = try Database(url: file, readOnly: true)
        guard try store.scalar("PRAGMA application_id")?.int == 0x4c494645,
              let version = try store.scalar("PRAGMA user_version")?.int, (1...3).contains(version),
              let library = try store.scalar("SELECT value FROM metadata WHERE key='library'")?.uuid
        else { throw LibraryError.unsupportedSchema }
        self.id = library
        isRecovered = try store.scalar("SELECT value FROM metadata WHERE key='restored'") != nil
        credentialCopyMarker = try store.scalar("SELECT value FROM metadata WHERE key='credentialCopyMarker'")?.uuid
        self.db = store
    }

    public init(at url: URL) throws {
        let store = try Database(url: url)
        id = try store.prepare(library: nil)
        isRecovered = try store.scalar("SELECT value FROM metadata WHERE key='restored'") != nil
        credentialCopyMarker = try Self.localCredentialMarker(store)
        db = store
    }

    init(at url: URL, restoring id: UUID) throws {
        let store = try Database(url: url)
        self.id = try store.prepare(library: id)
        isRecovered = true
        credentialCopyMarker = try Self.localCredentialMarker(store)
        db = store
    }

    private static func localCredentialMarker(_ store: Database) throws -> UUID {
        try store.transaction(write: true) {
            try store.run("INSERT OR IGNORE INTO metadata VALUES ('credentialCopyMarker', ?)", [.id(UUID())])
            guard let marker = try store.scalar("SELECT value FROM metadata WHERE key='credentialCopyMarker'")?.uuid
            else { throw LibraryError.corrupt }
            return marker
        }
    }

    struct RequestBody: Encodable {
        let changes: [Change]
        let files: [String]
        let author: String
        let reason: String
        let validating: [Reference]
        var constraints: CommitConstraints? = nil
    }

    @discardableResult
    public func commit(_ changes: [Change], originals: [Data] = [], author: String = "user",
        reason: String, request: UUID = UUID(), validating: [Reference] = [],
        constraints: CommitConstraints? = nil, beforeCommit: (@Sendable () throws -> Void)? = nil
    ) throws -> [Record] {
        guard !changes.isEmpty, !author.isEmpty, !reason.isEmpty else { throw LibraryError.invalidCommand }
        guard originals.allSatisfy({ $0.count <= 256 * 1024 * 1024 }) else { throw LibraryError.tooLarge }
        let files = originals.map(digest)
        let fingerprint = try digest(encode(RequestBody(changes: changes, files: files, author: author,
                                                      reason: reason, validating: validating, constraints: constraints)))
        return try db.transaction(write: true) {
            if let constraints { try checkConstraints(constraints) }
            let applied = try apply(changes, originals: originals, files: files, author: author, reason: reason,
                      request: request, fingerprint: fingerprint, validating: validating, beforeCommit: nil)
            if let constraints { try checkConstraints(constraints) }
            try beforeCommit?()
            return applied
        }
    }

    /// The routes and the current heads must be checked under the same lock.
    /// Batch request bodies so a large restore need not retain all originals
    /// and all generated revisions in memory. Roll back every batch on error.
    func quarantineRecoveredObjects(_ identify: () throws -> Set<UUID>) throws -> Int {
        guard isRecovered else { throw LibraryError.wrongLibrary }
        return try db.transaction(write: true) {
            var batch = [Change](), bytes: Int64 = 0, total = 0
            for object in try identify().sorted(by: { $0.uuidString < $1.uuidString }) {
                try Task.checkCancellation()
                guard let size = try db.scalar("""
                    SELECT length(snapshot) FROM revisions WHERE object=? ORDER BY seq DESC LIMIT 1
                    """, [.id(object)])?.int else { continue }
                if batch.count >= 256 || bytes + size > 4_194_304 {
                    try applyRecoveryBatch(batch)
                    batch.removeAll(keepingCapacity: true)
                    bytes = 0
                }
                let current = try fetch(Reference(library: id, object: object))
                if current.content.excluded || current.space == .restricted { continue }
                var protected = current.content
                protected.fields["memory"] = "quarantined"
                batch.append(.revise(base: current.ref, content: protected))
                bytes += size
                total += 1
            }
            try applyRecoveryBatch(batch)
            return total
        }
    }

    private func applyRecoveryBatch(_ batch: [Change]) throws {
        guard !batch.isEmpty else { return }
        let reason = "privacy.preserveLocalExclusions"
        let body = RequestBody(changes: batch, files: [], author: "user", reason: reason, validating: [])
        _ = try apply(batch, originals: [], files: [], author: "user", reason: reason, request: UUID(),
                      fingerprint: digest(try encode(body)), validating: [], beforeCommit: nil)
    }

    /// Membership reads and writes share the same cross-process lock as a normal command.
    /// This guards an item that has no parent at the start of a move as well as the target.
    func editFolders(reason: String, _ plan: () throws -> [Change]) throws -> [Record] {
        try db.transaction(write: true) {
            let changes = try plan()
            guard !changes.isEmpty else { return [] }
            let body = RequestBody(changes: changes, files: [], author: "user", reason: reason, validating: [])
            return try apply(changes, originals: [], files: [], author: "user", reason: reason,
                             request: UUID(), fingerprint: digest(try encode(body)), validating: [], beforeCommit: nil)
        }
    }

    private func apply(_ changes: [Change], originals: [Data], files: [String], author: String,
                       reason: String, request: UUID, fingerprint: String, validating: [Reference],
                       beforeCommit: (@Sendable () throws -> Void)?) throws -> [Record] {
        let records: [Record]
        let markers = try erasureMarkers()
        guard !markers.contains(where: { $0.requests.contains(request) }) else { throw LibraryError.repeatedRequest }
        if let prior = try db.run("SELECT fingerprint,versions FROM receipts WHERE id=?", [.id(request)]).first {
            guard prior[0].text == fingerprint, let data = prior[1].data else { throw LibraryError.repeatedRequest }
            let refs = try JSONDecoder().decode([Reference].self, from: data)
            records = try refs.map { try fetch($0) }
        } else {
            for (hash, bytes) in zip(files, originals) {
                try db.run("INSERT OR IGNORE INTO originals VALUES(?,?)", [.text(hash), .data(bytes)])
            }
            records = try changes.map { change in
                let record = try make(change, author: author, reason: reason)
                if record.kind == "folder", author != "user" { throw LibraryError.unavailable }
                guard record.kind != ErasureMarker.kind,
                    !markers.contains(where: { $0.objects.contains(record.id) })
                else { throw LibraryError.deleted }
                try append(record)
                return record
            }
            guard Set(files).isSubset(of: Set(records.compactMap(\.content.original))) else {
                throw LibraryError.invalidCommand
            }
            if records.contains(where: { $0.kind == "folder" }) {
                _ = try folderHierarchy()
            }
            try db.run("INSERT INTO receipts VALUES(?,?,?)",
                       [.id(request), .text(fingerprint), .data(try encode(records.map(\.ref)))])
        }
        for ref in validating { _ = try project(ref, as: .selection(validating)) }
        try beforeCommit?()
        return records
    }

    private func make(_ change: Change, author: String, reason: String) throws -> Record {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        switch change {
        case let .create(object, kind, space, content, schema):
            return try make(.insert(id: object, revision: UUID(), kind: kind, space: space,
                                    content: content, schema: schema), author: author, reason: reason)
        case let .insert(object, revision, kind, space, content, schema):
            return Record(library: id, id: object, kind: kind, space: space, schema: schema, content: content,
                          revision: revision, previous: nil, author: author, reason: reason, recordedMS: now)
        case let .revise(base, content):
            guard base.fragment == nil, base.revision != nil else { throw LibraryError.invalidReference }
            let current = try fetch(base.latest)
            guard current.revision == base.revision else { throw LibraryError.conflict }
            if current.kind == "folder" && content.deleted {
                // A folder cannot silently hide or reparent its children on removal.
                guard current.content.links.isEmpty, content.links.isEmpty else { throw LibraryError.invalidCommand }
            }
            if current.content.fields["locked"] == "true" {
                var unlocked = current.content
                unlocked.fields["locked"] = nil
                var tighter = current.content
                tighter.fields["memory"] = "quarantined"
                guard author == "user", content == unlocked || (content == tighter && !current.content.excluded)
                else { throw LibraryError.locked }
            }
            return Record(library: id, id: current.id, kind: current.kind, space: current.space, schema: current.schema,
                          content: content, revision: UUID(), previous: current.revision, author: author,
                          reason: reason, recordedMS: max(now, current.recordedMS))
        }
    }

    func append(_ record: Record) throws {
        let c = record.content
        guard record.library == id, record.schema > 0, !record.kind.isEmpty, record.kind.utf8.count <= 160,
            record.kind.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0)
                || (97...122).contains($0) || [45, 46, 95].contains($0) }),
            !record.author.isEmpty, !record.reason.isEmpty,
            !c.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            (c.edge != nil) == (record.kind == "relation"),
            c.fragments.count <= 10_000, c.links.count <= 100_000,
            Set(c.fragments.map(\.id)).count == c.fragments.count,
            (c.uncertaintyMS ?? 0) >= 0,
            (c.validFromMS ?? Int64.min) <= (c.validUntilMS ?? Int64.max)
        else { throw LibraryError.invalidCommand }
        if let edge = c.edge, edge.kind.isEmpty || edge.status.isEmpty { throw LibraryError.invalidCommand }
        if let previous = record.previous {
            let prior = try fetch(record.ref.latest)
            guard prior.revision == previous, prior.space == record.space, prior.kind == record.kind,
                prior.schema <= record.schema, prior.recordedMS <= record.recordedMS else { throw LibraryError.conflict }
        } else if try db.scalar("SELECT rev FROM revisions WHERE object=? ORDER BY seq DESC LIMIT 1", [.id(record.id)]) != nil {
            throw LibraryError.conflict
        }
        for fragment in c.fragments { try fragment.validate(in: c) }
        if record.kind == "folder" { try validateFolder(record) }
        for link in Set(try record.archiveTargets()) {
            guard link.revision != nil, link.library == id else { throw LibraryError.invalidLink }
            let target = try fetch(link)
            if record.kind == "folder" {
                guard Self.isAtlasKind(target.kind), !target.content.deleted else { throw LibraryError.invalidLink }
            }
        }
        if let hash = c.original {
            guard Self.validHash(hash), try db.scalar("SELECT 1 FROM originals WHERE hash=?", [.text(hash)]) != nil
            else { throw LibraryError.offline }
        }
        let data = try encode(record)
        guard data.count <= 32 * 1024 * 1024 else { throw LibraryError.tooLarge }
        try db.run("""
            INSERT INTO revisions(rev,object,previous,at,original,snapshot,checksum)
            VALUES (?,?,?,?,?,?,?)
            """, [.id(record.revision), .id(record.id), .id(record.previous), .int(record.recordedMS),
                  c.original.map(Value.text) ?? .null, .data(data), .text(digest(data))])
        guard let seq = try db.scalar("SELECT last_insert_rowid()")?.int else { throw LibraryError.corrupt }
        try index(record, sequence: seq)
    }

    static func validHash(_ s: String) -> Bool {
        s.utf8.count == 64 && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func decode(_ row: [Value]) throws -> Record {
        guard let data = row[0].data, let hash = row[1].text, digest(data) == hash else { throw LibraryError.corrupt }
        return try JSONDecoder().decode(Record.self, from: data)
    }

    func fetch(_ ref: Reference) throws -> Record {
        guard ref.library == id else { throw LibraryError.wrongLibrary }
        guard ref.revision != nil || ref.fragment == nil else { throw LibraryError.invalidReference }
        let row: [Value]?
        if let revision = ref.revision {
            row = try db.run("SELECT snapshot,checksum FROM revisions WHERE rev=? AND object=?",
                             [.id(revision), .id(ref.object)]).first
        } else {
            row = try db.run("""
                SELECT snapshot,checksum FROM revisions WHERE object=? ORDER BY seq DESC LIMIT 1
                """, [.id(ref.object)]).first
        }
        guard let row else { throw LibraryError.unavailable }
        let record = try Self.decode(row)
        guard record.library == id, record.id == ref.object,
            ref.revision == nil || ref.revision == record.revision else { throw LibraryError.corrupt }
        if let part = ref.fragment, !record.content.fragments.contains(where: { $0.id == part }) {
            throw LibraryError.invalidAnchor
        }
        return record
    }

    public func read(_ ref: Reference) throws -> Record { try fetch(ref) }
    public func latest(_ ref: Reference) throws -> Record { try fetch(ref.latest) }

    public func original(_ ref: Reference) throws -> Data {
        try db.transaction {
            guard let hash = try fetch(ref).content.original,
                let bytes = try db.scalar("SELECT bytes FROM originals WHERE hash=?", [.text(hash)])?.data
            else { throw LibraryError.offline }
            guard digest(bytes) == hash else { throw LibraryError.corrupt }
            return bytes
        }
    }

    public func history(_ ref: Reference) throws -> [Record] {
        _ = try fetch(ref)
        return try db.run("SELECT snapshot,checksum FROM revisions WHERE object=? ORDER BY seq DESC",
                          [.id(ref.object)]).map(Self.decode)
    }

    /// A cheap invalidation token for other windows or a coordinating CLI.
    /// It is never exposed through an Agent capability.
    public func changeSequence() throws -> Int64 {
        try db.scalar("SELECT COALESCE(MAX(seq), 0) FROM revisions")?.int ?? 0
    }

    public func changes(after sequence: Int64, limit: Int) throws -> [(Int64, Record)] {
        guard sequence >= 0, (1...1000).contains(limit) else { throw LibraryError.invalidRange }
        return try db.run("SELECT snapshot,checksum,seq FROM revisions WHERE seq>? ORDER BY seq LIMIT ?",
                          [.int(sequence), .int(Int64(limit))]).map { row in
            guard let n = row[2].int else { throw LibraryError.corrupt }
            return (n, try Self.decode(row))
        }
    }

    public func duplicates(of digest: String) throws -> [Reference] {
        try db.run("SELECT object,rev FROM revisions WHERE original=? ORDER BY seq", [.text(digest)]).map { row in
            guard let object = row[0].uuid, let revision = row[1].uuid else { throw LibraryError.corrupt }
            return Reference(library: id, object: object, revision: revision)
        }
    }

    /// Undo is a new revision, so pinned links and a concurrent window's baseline remain meaningful.
    @discardableResult
    public func restoreRevision(_ historical: Reference, replacing current: Reference) throws -> Record {
        guard historical.object == current.object, historical.revision != nil else { throw LibraryError.invalidReference }
        var content = try fetch(historical).content
        let policy = try fetch(current).content.fields
        for key in ["memory", "deleted", "locked"] { content.fields[key] = policy[key] }
        return try commit([.revise(base: current, content: content)], reason: "Restore revision \(historical.url)")[0]
    }
}
