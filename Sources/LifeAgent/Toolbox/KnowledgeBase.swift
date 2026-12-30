import Foundation
import LifeCore

public struct KnowledgeBinding: Identifiable, Sendable, Equatable {
    public var id: UUID { ref.object }
    public let ref: Reference
    public let name: String
    public let folder: Reference
    public let space: Space
    public let github: GitHubSource?
    public let count: Int
    public let commitSHA: String?
}

public enum KnowledgeState: String, Sendable, CaseIterable {
    case new, changed, unchanged, duplicate, conflict, missing
}

/// A path can suggest a manual comparison. It can never retarget a reference
/// or grant permission to append a revision.
public enum KnowledgeMatch: String, Sendable {
    case none, pathCandidate, declaredID
}

public struct KnowledgeItem: Identifiable, Sendable {
    public let id: UUID
    public let path: String
    public let bytes: Int
    /// SHA-256 of the exact input, including any original encoding prefix.
    /// A missing file has no bytes to approve.
    public let sourceDigest: String?
    public let text: String
    public let state: KnowledgeState
    public let previous: Reference?
    public let match: KnowledgeMatch
    public let issue: KnowledgeError?
    public var selectable: Bool { [.new, .changed, .duplicate].contains(state) }

    fileprivate let slot: Int?
    fileprivate let proposal: Proposal?
}

public struct KnowledgeSync: Sendable {
    public let binding: KnowledgeBinding
    /// The selected documents alone, in preview order, with the exact committed revisions.
    public let records: [Record]
}

/// Immutable staged bytes. No network, directory URLs, security-scoped bookmarks,
/// access tokens or executable connection details enter the portable library.
public struct KnowledgePreview: Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public let space: Space
    public let github: GitHubSource?
    public let commitSHA: String?
    public let skipped: Int
    public let items: [KnowledgeItem]
    public let expires: Date
    public var suggested: Set<UUID> { Set(items.filter { $0.state == .new }.map(\.id)) }

    fileprivate let bindingID = UUID()
    fileprivate let library: Library
    fileprivate let permit: ReviewPermit
    fileprivate let prior: Baseline
    fileprivate let folders: [String: FolderPlan]

    public func revoke() { permit.revoke() }
}

private struct Proposal: Sendable {
    let revision = UUID()
    let content: Content
    let data: Data
    let sourceID: UUID?
}

private struct FolderPlan: Sendable {
    let pin: Reference
    let current: Record?
}

/// References are stored only in Content.links, in directory order followed by
/// document order. Like a folder, an enrollment pin identifies the initial version;
/// each update compares the actual live version against the last imported content.
private struct BindingData: Codable, Sendable {
    static let kind = "org.lifeos.knowledge"
    var schema = 1
    let space: Space
    let github: GitHubSource?
    var commitSHA: String?
    var directories = [String]()
    var documents = [Entry]()
    struct Entry: Codable, Sendable {
        let path: String
        let sourceID: UUID?
        let contentDigest: String
    }

    static func encode(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    static func decode(_ record: Record) throws -> Self {
        guard record.kind == kind, record.schema == 1, record.space == .restricted,
              record.content.fields["binding"] == "active", !record.content.deleted,
              let bytes = record.content.payload, bytes.count <= 4_194_304,
              let data = try? JSONDecoder().decode(Self.self, from: bytes),
              data.schema == 1, data.directories.first == "",
              data.directories.count <= SourcePath.maxFolders, data.documents.count <= SourcePath.maxDocuments,
              record.content.links.count == data.directories.count + data.documents.count,
              Set(record.content.links.map(\.object)).count == record.content.links.count,
              record.content.links.allSatisfy({ $0.fragment == nil && $0.revision != nil && $0.library == record.library }),
              data.directories.dropFirst().allSatisfy(SourcePath.valid),
              data.documents.allSatisfy({ SourcePath.valid($0.path) && SourcePath.accepts($0.path)
                  && $0.contentDigest.utf8.count == 64 }),
              Set(data.directories + data.documents.map(\.path)).count == record.content.links.count,
              (data.github == nil) == (data.commitSHA == nil),
              data.commitSHA.map({ $0.utf8.count == 40 && $0.utf8.allSatisfy("0123456789abcdef".utf8.contains) }) ?? true
        else { throw KnowledgeError.damagedBinding }
        let keys = data.documents.compactMap(\.sourceID)
        guard Set(keys).count == keys.count else { throw KnowledgeError.damagedBinding }
        try data.github?.validate()
        return data
    }

    func summary(_ record: Record, folder: Reference) -> KnowledgeBinding {
        KnowledgeBinding(ref: record.ref, name: record.content.title, folder: folder,
                         space: space, github: github, count: documents.count, commitSHA: commitSHA)
    }
}

private struct Baseline: Sendable {
    let record: Record?
    let metadata: BindingData
    let folders: [String: FolderPlan]
    var enrolled: [Reference] { Array(record?.content.links.dropFirst(metadata.directories.count) ?? []) }
}

public actor KnowledgeBase {
    private let library: Library
    private let fetch: RepositoryFetch
    private nonisolated let lifetime = ReviewPermit(expires: .distantFuture)

    public init(library: Library) {
        self.library = library
        self.fetch = { url, limit, authorize in
            try await ModelGateway().fetchGitHub(url, maxBytes: limit, authorize: authorize)
        }
    }

    /// Synthetic protocol tests use the same pinning, path checks and importer.
    init(library: Library, fetch: @escaping RepositoryFetch) {
        self.library = library
        self.fetch = fetch
    }

    /// Synchronously invalidate this instance and every staged preview, including
    /// copies held by other windows. A subsequent session uses a new KnowledgeBase.
    public nonisolated func close() { lifetime.revoke() }

    /// Include detached bindings in the owner-side CLI confirmation baseline.
    /// An unrelated write must not invalidate review or change the receipt key.
    public func latestEnrollment(named name: String) async throws -> Reference? {
        var offset = 0
        while true {
            try lifetime.check()
            let rows = try await library.list(kind: BindingData.kind, limit: 128, offset: offset)
            if let record = rows.first(where: { $0.content.title == name }) { return record.ref }
            if rows.count < 128 { return nil }
            offset += rows.count
        }
    }

    public func bindings() async throws -> [KnowledgeBinding] {
        var offset = 0, seen = Set<UUID>(), values = [KnowledgeBinding]()
        while true {
            try lifetime.check()
            let records = try await library.list(kind: BindingData.kind, limit: 128, offset: offset)
            for record in records where record.content.fields["binding"] == "active" && seen.insert(record.id).inserted {
                let data = try BindingData.decode(record)
                let folder = try await library.latest(record.content.links[0])
                guard folder.kind == "folder" else { throw KnowledgeError.damagedBinding }
                values.append(data.summary(record, folder: folder.ref))
            }
            if records.count < 128 { return values }
            offset += records.count
        }
    }

    public func preview(directory: URL, name: String, space: Space = .study,
                        updating: Reference? = nil) async throws -> KnowledgePreview {
        try lifetime.check()
        let base = try await baseline(name: name, space: space, github: nil, updating: updating)
        try lifetime.check()
        var scan = DirectorySource()
        let source = try scan.snapshot(directory)
        return try await stage(source, name: name, base: base)
    }

    public func preview(github: GitHubSource, name: String, space: Space = .study,
                        updating: Reference? = nil, authorize: @escaping ModelAuthorization) async throws -> KnowledgePreview {
        try lifetime.check()
        let base = try await baseline(name: name, space: space, github: github, updating: updating)
        let source = try await github.snapshot(fetch: fetch) { [library, lifetime] in
            try lifetime.check()
            if let updating, try await library.latest(updating).ref != updating { throw KnowledgeError.stalePreview }
            try await authorize()
            try lifetime.check()
        }
        return try await stage(source, name: name, base: base)
    }

    /// A stale preview cannot re-enable a detached binding. File originals, folder
    /// placement, old versions and the detach event remain available to the owner.
    public func detach(_ binding: Reference) async throws {
        try lifetime.check()
        let record = try await library.latest(binding)
        guard binding == record.ref else { throw KnowledgeError.stalePreview }
        _ = try BindingData.decode(record)
        var content = record.content
        content.fields["binding"] = "detached"
        try await library.commit([.revise(base: binding, content: content)], reason: "knowledge.detach",
                                 beforeCommit: { [lifetime] in try lifetime.check() })
    }

    private func baseline(name: String, space: Space, github: GitHubSource?,
                          updating: Reference?) async throws -> Baseline {
        guard SourcePath.validLabel(name) else { throw KnowledgeError.invalidSource }
        try github?.validate()
        guard let updating else {
            return Baseline(record: nil, metadata: BindingData(space: space, github: github), folders: [:])
        }
        let record = try await library.latest(updating)
        guard record.ref == updating else { throw KnowledgeError.stalePreview }
        let data = try BindingData.decode(record)
        guard data.space == space, data.github == github, record.content.title == name
        else { throw KnowledgeError.conflict }
        var folders = [String: FolderPlan]()
        for (path, ref) in zip(data.directories, record.content.links) {
            let current = try await library.latest(ref)
            guard current.kind == "folder", current.space == space, !current.content.deleted
            else { throw KnowledgeError.conflict }
            folders[path] = FolderPlan(pin: ref, current: current)
        }
        return Baseline(record: record, metadata: data, folders: folders)
    }

    private func stage(_ source: FrozenSource, name: String, base: Baseline) async throws -> KnowledgePreview {
        let state = base.metadata
        let byPath = Dictionary(uniqueKeysWithValues: state.documents.enumerated().map { ($1.path, $0) })
        let byID = Dictionary(uniqueKeysWithValues: state.documents.enumerated().compactMap { i, entry in
            entry.sourceID.map { ($0, i) }
        })
        let incoming = try source.documents.map { try ParsedDocument($0, commit: source.commitSHA) }
        let declared = Dictionary(grouping: incoming.compactMap(\.key), by: { $0 })
        let candidates = incoming.map { doc in doc.key.flatMap { byID[$0] } ?? byPath[doc.path] }
        let collisions = Dictionary(grouping: candidates.compactMap { $0 }, by: { $0 })
        let enrolled = base.enrolled
        var items = [KnowledgeItem](), scanned = Set<String>(), folders = base.folders
        for (doc, slot) in zip(incoming, candidates) {
            try Task.checkCancellation()
            let existing: Record?
            if let slot { existing = try await library.latest(enrolled[slot]) }
            else { existing = nil }
            let match: KnowledgeMatch = if slot == nil { .none }
                else if doc.key.flatMap({ byID[$0] }) == slot { .declaredID }
                else { .pathCandidate }
            let repeated = !scanned.insert(doc.hash).inserted
            var conflict = doc.issue
            if let key = doc.key, declared[key]?.count != 1 { conflict = .conflict }
            if let slot, let existing {
                let old = state.documents[slot]
                let checksum = try digest(BindingData.encode(existing.content))
                if collisions[slot]?.count != 1 || existing.kind != "text" || existing.space != state.space
                    || existing.content.deleted || existing.content.fields["locked"] == "true"
                    || old.contentDigest != checksum || old.path != existing.content.fields["knowledge.path"]
                    || (old.sourceID != nil && old.sourceID != doc.key)
                    || (byPath[doc.path] != nil && byPath[doc.path] != slot) {
                    conflict = .conflict
                }
            }
            var proposal: Proposal?
            var status = KnowledgeState.conflict
            if conflict == nil, let imported = doc.content {
                if let existing {
                    if existing.content.original == imported.original,
                       existing.content.fields["knowledge.path"] == doc.path { status = .unchanged }
                    else { status = .changed }
                } else {
                    let prior = try await library.duplicates(of: doc.hash)
                    status = repeated || !prior.isEmpty ? .duplicate : .new
                }
                if status != .unchanged {
                    do {
                        let content = try doc.updated(from: existing, imported: imported)
                        proposal = Proposal(content: content, data: doc.bytes, sourceID: doc.key)
                    } catch is CancellationError { throw CancellationError() }
                    catch { status = .conflict; conflict = .conflict }
                }
            }
            if proposal != nil, slot == nil {
                var parent = SourcePath.parent(doc.path)
                while folders[parent] == nil {
                    guard folders.count < SourcePath.maxFolders else { throw KnowledgeError.limit }
                    let ref = Reference(library: library.id, object: UUID(), revision: UUID())
                    folders[parent] = FolderPlan(pin: ref, current: nil)
                    if parent.isEmpty { break }
                    parent = SourcePath.parent(parent)
                }
            }
            items.append(KnowledgeItem(id: UUID(), path: doc.path, bytes: doc.bytes.count, sourceDigest: doc.hash,
                                       text: doc.content?.text ?? "",
                                       state: status, previous: existing?.ref, match: match, issue: conflict,
                                       slot: slot, proposal: proposal))
        }
        for (slot, entry) in state.documents.enumerated() where collisions[slot] == nil {
            let previous = try await library.latest(enrolled[slot])
            items.append(KnowledgeItem(id: UUID(), path: entry.path, bytes: 0, sourceDigest: nil, text: "", state: .missing,
                                       previous: previous.ref, match: .none, issue: nil, slot: slot, proposal: nil))
        }
        try lifetime.check()
        let expires = Date.now.addingTimeInterval(600)
        return KnowledgePreview(id: UUID(), name: name, space: state.space, github: state.github,
                                commitSHA: source.commitSHA, skipped: source.skipped, items: items, expires: expires,
                                library: library, permit: ReviewPermit(expires: expires, parent: lifetime),
                                prior: base, folders: folders)
    }
}

// MARK: - Stable document keys and exact text anchors

private struct ParsedDocument {
    let path: String
    let bytes: Data
    let hash: String
    let content: Content?
    let key: UUID?
    let issue: KnowledgeError?

    init(_ file: FrozenDocument, commit: String?) throws {
        try Task.checkCancellation()
        self.path = file.path
        self.bytes = file.bytes
        self.hash = digest(file.bytes)
        let title = (file.path as NSString).lastPathComponent
        let item = try ImportItem(name: title, data: file.bytes)
        var raw = item.content
        guard item.kind == "text", raw.fields["extraction"] == "utf-8",
              !raw.text.utf8.contains(0), ["indexed", "empty"].contains(raw.fields["open.status"] ?? "")
        else {
            content = nil
            issue = raw.fields["open.status"] == "quota" ? .limit : .invalidDocument
            key = nil
            return
        }
        raw.fields["knowledge.path"] = file.path
        raw.fields["knowledge.commit"] = commit
        self.content = raw
        do {
            key = try Self.sourceID(raw)
            issue = nil
        } catch {
            key = nil
            issue = .invalidDocument
        }
    }

    /// An optional, external document key is scoped to this one binding. It never
    /// becomes a library object/revision identifier or an approval.
    private static func sourceID(_ content: Content) throws -> UUID? {
        var raw: String?
        if content.fields["open.format"] == "json" {
            let value = try JSONSerialization.jsonObject(with: Data(content.text.utf8), options: .fragmentsAllowed)
            if let field = (value as? [String: Any])?["lifeosID"] {
                guard let key = field as? String else { throw KnowledgeError.invalidDocument }
                raw = key
            }
        } else {
            let lines = content.text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            guard lines.first == "---", let end = lines.dropFirst().firstIndex(of: "---") else { return nil }
            for line in lines[1..<end] where line.hasPrefix("lifeosID:") {
                guard raw == nil else { throw KnowledgeError.invalidDocument }
                raw = String(line.dropFirst("lifeosID:".count)).trimmingCharacters(in: .whitespaces)
            }
        }
        guard let raw else { return nil }
        guard let id = UUID(uuidString: raw) else { throw KnowledgeError.invalidDocument }
        return id
    }

    func updated(from prior: Record?, imported: Content) throws -> Content {
        guard let prior else { return imported }
        guard prior.content.fields["open.format"] == imported.fields["open.format"] else { throw KnowledgeError.conflict }
        var next = try OpenFormats.revising(prior.content, text: imported.text)
        next.original = imported.original
        next.title = imported.title
        next.fields["filename"] = imported.fields["filename"]
        next.fields["knowledge.path"] = imported.fields["knowledge.path"]
        next.fields["knowledge.commit"] = imported.fields["knowledge.commit"]
        return next
    }
}

// MARK: - Atomic owner confirmation

extension KnowledgeBase {
    /// Each selected ID denotes the bytes and (for an update) the precise base
    /// displayed to the owner. Editing or replacing a source after preview does
    /// not update the preview. A repeated command returns its original receipt.
    @discardableResult
    public func commit(_ preview: KnowledgePreview, selected: Set<UUID>,
                       request: UUID? = nil) async throws -> KnowledgeSync {
        try lifetime.check()
        guard library === preview.library else { throw KnowledgeError.stalePreview }
        let permit = preview.permit
        try permit.check()
        let approved = preview.items.filter { selected.contains($0.id) }
        guard !approved.isEmpty, approved.count == selected.count, approved.allSatisfy(\.selectable)
        else { throw KnowledgeError.noSelection }
        let old = preview.prior
        var state = old.metadata
        state.commitSHA = preview.commitSHA
        var files = old.enrolled
        var newDirectories = Set<String>()
        var additions = [String: [Reference]]()
        var changes = [Change]()
        var originals = [Data]()
        for item in approved {
            try permit.check()
            guard let proposal = item.proposal else { throw KnowledgeError.conflict }
            let checksum = try digest(BindingData.encode(proposal.content))
            let entry = BindingData.Entry(path: item.path, sourceID: proposal.sourceID, contentDigest: checksum)
            originals.append(proposal.data)
            if let slot = item.slot, let base = item.previous {
                guard state.documents.indices.contains(slot), base.object == files[slot].object
                else { throw KnowledgeError.conflict }
                changes.append(.revise(base: base, content: proposal.content))
                state.documents[slot] = entry
            } else {
                let ref = Reference(library: library.id, object: item.id, revision: proposal.revision)
                changes.append(.insert(id: item.id, revision: proposal.revision, kind: "text",
                                       space: state.space, content: proposal.content))
                state.documents.append(entry)
                files.append(ref)
                var path = SourcePath.parent(item.path)
                additions[path, default: []].append(ref)
                while preview.folders[path]?.current == nil {
                    guard preview.folders[path] != nil else { throw KnowledgeError.conflict }
                    newDirectories.insert(path)
                    if path.isEmpty { break }
                    path = SourcePath.parent(path)
                }
            }
        }
        guard state.documents.count <= SourcePath.maxDocuments else { throw KnowledgeError.limit }

        // Parents precede children in directory order. Insert in reverse so every
        // pinned placement points to a version already present in this transaction.
        let directories = newDirectories.sorted()
        for path in directories where !path.isEmpty {
            guard let pin = preview.folders[path]?.pin else { throw KnowledgeError.conflict }
            additions[SourcePath.parent(path), default: []].append(pin)
        }
        state.directories += directories
        guard state.directories.first == "", let root = preview.folders[""] else { throw KnowledgeError.conflict }
        guard Set(state.directories + state.documents.map(\.path)).count == state.directories.count + state.documents.count
        else { throw KnowledgeError.conflict }
        for path in state.directories.reversed() {
            guard let children = additions[path] else { continue }
            guard let folder = preview.folders[path], let revision = folder.pin.revision else {
                throw KnowledgeError.conflict
            }
            if let current = folder.current {
                var content = current.content
                content.links += children
                changes.append(.revise(base: current.ref, content: content))
            } else {
                let title = path.isEmpty ? preview.name : (path as NSString).lastPathComponent
                changes.append(.insert(id: folder.pin.object, revision: revision, kind: "folder",
                                       space: state.space, content: Content(title: title, links: children)))
            }
        }
        let folderPins = try state.directories.map { path -> Reference in
            guard let pin = preview.folders[path]?.pin else { throw KnowledgeError.conflict }
            return pin
        }
        let location = preview.github.map { "GitHub · \($0.owner)/\($0.repository) @ \($0.ref)" } ?? "Local"
        var description = old.record?.content ?? Content(title: preview.name)
        description.text = "\(location) · \(files.count) · Markdown / JSON"
        description.links = folderPins + files
        description.fields["binding"] = "active"
        description.payload = try BindingData.encode(state)
        if let parent = old.record {
            changes.append(.revise(base: parent.ref, content: description))
        } else {
            changes.append(.create(id: preview.bindingID, kind: BindingData.kind, space: .restricted, content: description))
        }
        let result = try await library.commit(changes, originals: originals, reason: "knowledge.sync",
                                              request: request ?? preview.id,
                                              beforeCommit: { [lifetime] in
                                                  try lifetime.check()
                                                  try permit.check()
                                              })
        guard let record = result.last else { throw KnowledgeError.damagedBinding }
        let folder = result.first(where: { $0.id == root.pin.object })?.ref ?? root.current?.ref ?? root.pin
        return KnowledgeSync(binding: state.summary(record, folder: folder), records: Array(result.prefix(approved.count)))
    }
}
