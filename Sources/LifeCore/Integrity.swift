import Foundation

public struct LibraryCheck: Sendable, Codable {
    public struct Issue: Codable, Sendable {
        public let code: String
        public let revision: UUID?
    }
    public let library: UUID
    public fileprivate(set) var revisions = 0
    public fileprivate(set) var originals = 0
    public fileprivate(set) var issues: [Issue] = []
    public fileprivate(set) var issueCount = 0
    public fileprivate(set) var nonIndexIssues = 0

    fileprivate mutating func flag(_ code: String, _ id: UUID? = nil) {
        issueCount += 1
        if !code.hasPrefix("index.") { nonIndexIssues += 1 }
        if issues.count < 1000 { issues.append(Issue(code: code, revision: id)) }
    }
}

extension Library {
    public func check() throws -> LibraryCheck {
        try db.transaction {
            var report = LibraryCheck(library: id)
            let hasGlyphs = try db.scalar("PRAGMA user_version")?.int == 3
            let documentQuery = hasGlyphs
                ? "SELECT d.fragment,d.body,t.body,g.tokens FROM docs d LEFT JOIN terms t ON t.rowid=d.id LEFT JOIN glyphs g ON g.rowid=d.id WHERE d.object=? ORDER BY d.id"
                : "SELECT d.fragment,d.body,t.body FROM docs d LEFT JOIN terms t ON t.rowid=d.id WHERE d.object=? ORDER BY d.id"
            try db.each("PRAGMA quick_check") { row in
                if row[0].text != "ok" { report.flag("sqlite.integrity") }
            }
            try db.each("PRAGMA foreign_key_check") { _ in report.flag("reference.foreignKey") }
            try db.each("SELECT hash,bytes FROM originals") { row in
                report.originals += 1
                guard let data = row[1].data, digest(data) == row[0].text else {
                    report.flag("original.checksum")
                    return
                }
            }
            try db.each("""
                SELECT r.snapshot,r.checksum,r.rev,r.object,r.previous,r.original,r.at,r.seq,
                    (SELECT rev FROM revisions p WHERE p.object=r.object AND p.seq<r.seq ORDER BY seq DESC LIMIT 1),
                    (SELECT max(seq) FROM revisions p WHERE p.object=r.object)
                FROM revisions r ORDER BY seq
                """) { row in
                report.revisions += 1
                guard let r = try? Self.decode(row), r.library == id, r.id == row[3].uuid, r.revision == row[2].uuid,
                    r.content.original == row[5].text, r.recordedMS == row[6].int else {
                    report.flag("revision.snapshot", row[2].uuid)
                    return
                }
                if row[4] != row[8] || row[4].uuid != r.previous { report.flag("revision.chain", r.revision) }
                if let previous = r.previous {
                    let ref = Reference(library: id, object: r.id, revision: previous)
                    if let prior = try? fetch(ref) {
                        if prior.kind != r.kind || prior.space != r.space || prior.schema > r.schema ||
                            prior.recordedMS > r.recordedMS { report.flag("revision.boundary", r.revision) }
                    } else { report.flag("revision.previous", r.revision) }
                }
                if Set(r.content.fragments.map(\.id)).count != r.content.fragments.count {
                    report.flag("fragment.duplicate", r.revision)
                }
                for fragment in r.content.fragments {
                    do { try fragment.validate(in: r.content) }
                    catch { report.flag("fragment.anchor", r.revision) }
                }
                let targets = try? r.archiveTargets()
                if targets == nil { report.flag("selection.payload", r.revision) }
                for ref in targets ?? r.content.targets {
                    if ref.revision == nil || (try? fetch(ref)) == nil { report.flag("reference.target", r.revision) }
                }
                if row[7] == row[9] {
                    let object = Value.id(r.id)
                    let head = try db.run("SELECT rev,kind,space,seq,occurred,hidden FROM heads WHERE object=?", [object]).first
                    let expected: [Value] = [.id(r.revision), .text(r.kind), .text(r.space.rawValue), row[7],
                        .int(r.content.occurredMS ?? r.recordedMS), .int(r.content.deleted ? 1 : 0)]
                    if head != expected { report.flag("index.head", r.revision) }
                    let edge = try db.run("SELECT src,dst,kind FROM edges WHERE object=?", [object]).first
                    let expectedEdge: [Value]? = r.content.deleted ? nil : r.content.edge.map {
                        [.id($0.from.object), .id($0.to.object), .text($0.kind)]
                    }
                    if edge != expectedEdge { report.flag("index.relation", r.revision) }
                    let links = Set(try db.run("SELECT target,fragment FROM dependencies WHERE source=?", [object])
                        .map { ($0[0].text ?? "") + ":" + ($0[1].text ?? "") })
                    let expectedLinks = Set(r.content.links.map { $0.object.uuidString + ":" + ($0.fragment?.uuidString ?? "") })
                    if links != (r.content.deleted ? [] : expectedLinks) { report.flag("index.dependency", r.revision) }
                    let docs = try db.run(documentQuery, [object])
                    var expectedDocs = [[Value]]()
                    func rowFor(_ id: UUID?, _ body: String) -> [Value] {
                        let text = Self.normalized(body)
                        var row: [Value] = [.id(id), .text(text), .text(text)]
                        if hasGlyphs {
                            let tokens = Self.glyphs(text)
                            row.append(tokens.isEmpty ? .null : .text(tokens))
                        }
                        return row
                    }
                    if !r.content.deleted {
                        expectedDocs.append(rowFor(nil, r.content.title + "\n" + r.content.text))
                        for fragment in r.content.fragments {
                            expectedDocs.append(rowFor(fragment.id, fragment.quote))
                        }
                    }
                    if docs != expectedDocs { report.flag("index.search", r.revision) }
                }
            }
            for (name, statement) in [
                ("heads", "SELECT 1 FROM heads h WHERE NOT EXISTS (SELECT 1 FROM revisions r WHERE r.object=h.object)"),
                ("docs", "SELECT 1 FROM docs d LEFT JOIN heads h ON h.object=d.object WHERE h.object IS NULL"),
                ("terms", "SELECT 1 FROM terms t LEFT JOIN docs d ON d.id=t.rowid WHERE d.id IS NULL"),
                ("edges", "SELECT 1 FROM edges e LEFT JOIN heads h ON h.object=e.object WHERE h.object IS NULL"),
                ("dependencies", "SELECT 1 FROM dependencies d LEFT JOIN heads h ON h.object=d.source WHERE h.object IS NULL")
            ] {
                try db.each(statement) { _ in report.flag("index.orphan." + name) }
            }
            if hasGlyphs {
                try db.each("SELECT 1 FROM glyphs g LEFT JOIN docs d ON d.id=g.rowid WHERE d.id IS NULL") { _ in
                    report.flag("index.orphan.glyphs")
                }
            }
            do { _ = try folderHierarchy() }
            catch is CancellationError { throw CancellationError() }
            catch { report.flag("folder.hierarchy") }
            var receipted = Set<UUID>()
            try db.each("SELECT fingerprint,versions FROM receipts") { row in
                guard let hash = row[0].text, Self.validHash(hash), let data = row[1].data,
                      let refs = try? JSONDecoder().decode([Reference].self, from: data), !refs.isEmpty,
                      refs.allSatisfy({ $0.revision != nil && $0.fragment == nil && (try? fetch($0)) != nil })
                else { report.flag("receipt.target"); return }
                for ref in refs {
                    guard let revision = ref.revision, receipted.insert(revision).inserted else {
                        report.flag("receipt.duplicate", ref.revision)
                        continue
                    }
                }
            }
            if try db.scalar("SELECT value FROM metadata WHERE key='partial'") == nil,
                receipted.count != report.revisions { report.flag("receipt.missing") }
            try Task.checkCancellation()
            return report
        }
    }

    /// Repair only derived tables. A malformed source must first be reconciled by its owner.
    public func repairIndexes(recoveryPoint: URL) throws -> LibraryCheck {
        let initial = try check()
        guard initial.nonIndexIssues == 0
        else { throw LibraryError.corrupt }
        try export(to: recoveryPoint)
        try rebuild()
        return try check()
    }
}
