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

    fileprivate mutating func flag(_ code: String, _ id: UUID? = nil) {
        issueCount += 1
        if issues.count < 1000 { issues.append(Issue(code: code, revision: id)) }
    }
}

extension Library {
    public func check() throws -> LibraryCheck {
        try db.transaction {
            var report = LibraryCheck(library: id)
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
                for ref in r.content.targets {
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
                    let docs = try db.run("""
                        SELECT d.fragment,d.body,t.body FROM docs d LEFT JOIN terms t ON t.rowid=d.id
                        WHERE d.object=? ORDER BY d.id
                        """, [object])
                    var expectedDocs = [[Value]]()
                    if !r.content.deleted {
                        let value = Value.text(Self.normalized(r.content.title + "\n" + r.content.text))
                        expectedDocs.append([.null, value, value])
                        for fragment in r.content.fragments {
                            let quote = Value.text(Self.normalized(fragment.quote))
                            expectedDocs.append([.id(fragment.id), quote, quote])
                        }
                    }
                    if docs != expectedDocs { report.flag("index.search", r.revision) }
                }
            }
            try db.each("SELECT fingerprint,versions FROM receipts") { row in
                guard let hash = row[0].text, Self.validHash(hash), let data = row[1].data,
                      let refs = try? JSONDecoder().decode([Reference].self, from: data), !refs.isEmpty,
                      refs.allSatisfy({ $0.revision != nil && $0.fragment == nil && (try? fetch($0)) != nil })
                else { report.flag("receipt.target"); return }
            }
            try Task.checkCancellation()
            return report
        }
    }

    /// Repair only derived tables. A malformed source must first be reconciled by its owner.
    public func repairIndexes(recoveryPoint: URL) throws -> LibraryCheck {
        let initial = try check()
        guard initial.issueCount == initial.issues.count, initial.issues.allSatisfy({ $0.code.hasPrefix("index.") })
        else { throw LibraryError.corrupt }
        try export(to: recoveryPoint)
        try rebuild()
        return try check()
    }
}
