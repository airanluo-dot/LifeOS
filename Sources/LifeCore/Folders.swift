import Foundation

/// A folder revision is an ordered snapshot of its direct membership. Stored child pins
/// identify the version at placement. The live projection resolves their logical object IDs.
struct FolderHierarchy {
    var folders: [UUID: Record] = [:]
    var parents: [UUID: UUID] = [:]

    mutating func register(_ folder: Record) throws {
        guard folders.updateValue(folder, forKey: folder.id) == nil else { throw LibraryError.corrupt }
        for link in folder.content.links {
            guard parents.updateValue(folder.id, forKey: link.object) == nil else { throw LibraryError.conflict }
        }
    }

    func validate() throws {
        // Iterative cycle detection. A restored chain can be deeper than the process stack.
        var done = Set<UUID>()
        for id in folders.keys where !done.contains(id) {
            var branch = Set<UUID>()
            var next: UUID? = id
            while let node = next, !done.contains(node) {
                try Task.checkCancellation()
                guard branch.insert(node).inserted else { throw LibraryError.invalidLink }
                next = parents[node]
            }
            done.formUnion(branch)
        }
    }

    func resolve(_ ref: Reference?, in library: UUID) throws -> Record? {
        guard let ref else { return nil }
        guard ref.library == library else { throw LibraryError.wrongLibrary }
        guard ref.fragment == nil, ref.revision != nil else { throw LibraryError.invalidReference }
        guard let record = folders[ref.object], record.ref == ref else { throw LibraryError.conflict }
        return record
    }
}

/// A process-local observation of one SQLite connection. Deliberately non-Codable:
/// it can invalidate a derived view but cannot identify, authorize, or link to content.
public struct AtlasStamp: Equatable, Sendable {
    fileprivate let instance: UUID
    fileprivate let localChanges: Int64
    fileprivate let dataVersion: Int64
}

public struct AtlasSnapshot: Sendable {
    public let stamp: AtlasStamp
    public let items: [AtlasItem]
}

extension Library {
    /// Identifies kinds eligible for owner diagrams. Does not grant access to any record.
    public static func isAtlasKind(_ kind: String) -> Bool {
        !["relation", "approval", "org.lifeos.origin-map", ErasureMarker.kind].contains(kind)
    }

    func validateFolder(_ record: Record) throws {
        let c = record.content
        guard record.schema == 1 else { throw LibraryError.unsupportedSchema }
        guard !c.title.contains("/"), !c.title.contains("\\"), c.title != ".", c.title != "..",
              !c.title.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !c.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, c.title.utf8.count <= 1_024,
              c.text.isEmpty, c.fragments.isEmpty, c.edge == nil, c.original == nil, c.payload == nil,
              !c.deleted || c.links.isEmpty,
              c.links.allSatisfy({ $0.library == id && $0.fragment == nil && $0.revision != nil && $0.object != record.id }),
              Set(c.links.map(\.object)).count == c.links.count else { throw LibraryError.invalidLink }
    }

    func folderHierarchy() throws -> FolderHierarchy {
        var tree = FolderHierarchy()
        try db.each("""
            SELECT r.snapshot,r.checksum,h.rev,h.object,h.hidden FROM heads h JOIN revisions r
            ON r.seq=(SELECT max(seq) FROM revisions WHERE object=h.object) WHERE h.hidden=0 AND h.kind='folder'
            """) { row in
            let record = try Self.decode(row)
            guard record.id == row[3].uuid, record.revision == row[2].uuid, record.library == id,
                  record.kind == "folder", (row[4].int == 1) == record.content.deleted else { throw LibraryError.corrupt }
            try validateFolder(record)
            if !record.content.deleted { try tree.register(record) }
        }
        try tree.validate()
        return tree
    }

    /// Check the cache and read rows in the same transaction. SQLite's total_changes
    /// observes this connection, while data_version observes other writers. Neither
    /// number may be compared across different connections or library copies.
    public func atlasSnapshot(ifChangedSince stamp: AtlasStamp?) throws -> AtlasSnapshot? {
        try db.transaction {
            guard let local = try db.scalar("SELECT total_changes()")?.int,
                  let other = try db.scalar("PRAGMA data_version")?.int else { throw LibraryError.corrupt }
            let current = AtlasStamp(instance: instance, localChanges: local, dataVersion: other)
            guard stamp != current else { return nil }
            return try AtlasSnapshot(stamp: current, items: atlasItems())
        }
    }

    /// One read snapshot, lightweight metadata only, with no UI page limit.
    /// An unplaced object is a root. Empty folders are first-class rows.
    public func atlasItems() throws -> [AtlasItem] {
        try db.transaction {
            let tree = try folderHierarchy()
            var items: [UUID: AtlasItem] = [:], roots = [UUID]()
            // Skip the (often much larger) contiguous relation range in the covering byType index.
            // The sequence only sets the presentation order. It is never exposed as identity.
            let query = """
                WITH visible AS (
                    SELECT object,kind,seq FROM heads INDEXED BY byType WHERE hidden=0 AND kind<'relation'
                    UNION ALL
                    SELECT object,kind,seq FROM heads INDEXED BY byType WHERE hidden=0 AND kind>'relation'
                )
                SELECT h.object,r.rev,h.kind,json_extract(CAST(r.snapshot AS TEXT),'$.space'),r.at,
                       json_extract(CAST(r.snapshot AS TEXT),'$.content.title'),
                       json_extract(CAST(r.snapshot AS TEXT),'$.content.occurredMS')
                FROM visible h CROSS JOIN revisions r ON r.seq=h.seq AND r.object=h.object
                WHERE h.kind NOT IN ('approval','org.lifeos.origin-map','org.lifeos.erasure')
                ORDER BY CASE WHEN r.previous IS NULL THEN r.seq ELSE
                    (SELECT min(seq) FROM revisions p WHERE p.object=h.object) END
                """
            try db.each(query) { row in
                guard let object = row[0].uuid, let revision = row[1].uuid, let kind = row[2].text,
                      let space = row[3].text.flatMap(Space.init(rawValue:)), let recorded = row[4].int,
                      let title = row[5].text else { throw LibraryError.corrupt }
                let parent = tree.parents[object]
                let ref = Reference(library: id, object: object, revision: revision)
                items[object] = AtlasItem(ref: ref, title: title, kind: kind, space: space, parent: parent,
                                          occurredMS: row[6].int, recordedMS: recorded)
                if parent == nil { roots.append(object) }
            }
            var result = [AtlasItem](), stack = Array(roots.reversed())
            result.reserveCapacity(items.count)
            while let object = stack.popLast() {
                try Task.checkCancellation()
                guard let item = items.removeValue(forKey: object) else { continue } // child in Trash
                result.append(item)
                if let folder = tree.folders[object] {
                    stack.append(contentsOf: folder.content.links.reversed().map(\.object))
                }
            }
            guard items.isEmpty else { throw LibraryError.corrupt }
            return result
        }
    }

    /// Supply expecting from the displayed snapshot to detect a source folder that changed in another window.
    /// An empty list means the items were previously unplaced. The default uses the current placement.
    @discardableResult
    public func createFolder(title: String, under parent: Reference? = nil, children: [Reference] = [],
                             space: Space = .personal, expecting: [Reference]? = nil) throws -> Record {
        let folder = UUID(), revision = UUID()
        let ref = Reference(library: id, object: folder, revision: revision)
        let records = try editFolders(reason: "folder.create") {
            let insertion = Change.insert(id: folder, revision: revision, kind: "folder", space: space,
                content: Content(title: title.trimmingCharacters(in: .whitespacesAndNewlines), links: children))
            return [insertion] + (try placementChanges(children, into: parent, inserting: ref, expecting: expecting))
        }
        guard let created = records.first else { throw LibraryError.invalidCommand }
        return created
    }

    public func moveItems(_ items: [Reference], to folder: Reference?, expecting: [Reference]? = nil) throws {
        guard !items.isEmpty else { throw LibraryError.invalidCommand }
        _ = try editFolders(reason: "folder.move") {
            try placementChanges(items, into: folder, inserting: nil, expecting: expecting)
        }
    }

    @discardableResult
    public func renameFolder(_ ref: Reference, to title: String) throws -> Record {
        let records = try editFolders(reason: "folder.rename") {
            let folder = try fetch(ref)
            guard folder.kind == "folder", !folder.content.deleted, ref == folder.ref else {
                throw LibraryError.invalidReference
            }
            var content = folder.content
            content.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
            return [.revise(base: ref, content: content)]
        }
        guard let renamed = records.first else { throw LibraryError.invalidCommand }
        return renamed
    }

    private func placementChanges(_ items: [Reference], into folder: Reference?, inserting new: Reference?,
                                  expecting: [Reference]?) throws -> [Change] {
        let tree = try folderHierarchy()
        let destination = try tree.resolve(folder, in: id)
        let selected = Set(items.map(\.object))
        guard selected.count == items.count else { throw LibraryError.invalidCommand }
        for item in items {
            guard item.library == id else { throw LibraryError.wrongLibrary }
            guard item.revision != nil, item.fragment == nil else { throw LibraryError.invalidReference }
            let current = try fetch(item.latest)
            guard current.ref == item else { throw LibraryError.conflict }
            guard Self.isAtlasKind(current.kind), !current.content.deleted else { throw LibraryError.invalidCommand }
            var parent = tree.parents[item.object]
            while let ancestor = parent {
                // Moving a nested selection must not silently flatten its internal branches.
                guard !selected.contains(ancestor) else { throw LibraryError.invalidCommand }
                parent = tree.parents[ancestor]
            }
        }
        let sources = Set(selected.compactMap { tree.parents[$0] })
        if let expecting {
            let expected = Set(expecting)
            guard expected == Set(sources.compactMap { tree.folders[$0]?.ref }) else { throw LibraryError.conflict }
        }
        if let destination {
            var node: UUID? = destination.id
            while let object = node {
                guard !selected.contains(object) else { throw LibraryError.invalidLink }
                node = tree.parents[object]
            }
        }
        let moving = new == nil ? items.filter { tree.parents[$0.object] != destination?.id } : items
        let ids = Set(moving.map(\.object))
        var touched = sources
        if let destination { touched.insert(destination.id) }
        var changes: [Change] = []
        for source in touched.sorted(by: { $0.uuidString < $1.uuidString }) {
            guard let record = tree.folders[source] else { throw LibraryError.corrupt }
            var content = record.content
            content.links.removeAll { ids.contains($0.object) }
            if source == destination?.id {
                if let new { content.links.append(new) } else { content.links += moving }
            }
            guard content != record.content else { continue }
            changes.append(.revise(base: record.ref, content: content))
        }
        return changes
    }
}
