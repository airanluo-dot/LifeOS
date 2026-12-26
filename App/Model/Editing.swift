import Foundation
import LifeCore

/// Frozen inputs for the save sheet. Restoring a trail verifies each visit against the canonical links.
struct Capture: Sendable {
    enum Variant: String, Sendable { case bookmark, selection, trail }
    let type: Variant
    let links: [Reference]
    let visits: [Visit]
    let excluded: [Reference]
    private let basket: CollectionState?

    init(_ type: Variant, from context: WindowContext, at ref: Reference? = nil) {
        self.type = type
        self.basket = type == .selection ? context.basket : nil
        switch type {
        case .bookmark:
            let focus = ref ?? context.focus
            links = focus.map { [$0] } ?? []
            visits = context.navigation.current.flatMap { $0.ref == focus ? [$0] : nil } ?? []
            excluded = []
        case .selection:
            links = context.basket.items
            visits = []
            excluded = context.basket.excluded
        case .trail:
            visits = context.navigation.path
            links = visits.map(\.ref)
            excluded = []
        }
    }

    var title: String {
        switch type {
        case .bookmark: tr("Save Bookmark")
        case .selection: tr("Save Selection")
        case .trail: tr("Save Trail")
        }
    }

    func content(title: String, note: String) throws -> Content {
        guard !links.isEmpty else { throw WorkspaceError.empty }
        if let basket {
            var frozen = try basket.frozen(title: title)
            frozen.text = note
            return frozen
        }
        var fields = [String: String]()
        let encoder = JSONEncoder()
        if !visits.isEmpty {
            fields["visits"] = String(decoding: try encoder.encode(visits), as: UTF8.self)
        }
        return Content(title: title, text: note, links: links, fields: fields)
    }

    static func visits(in record: Record) -> [Visit] {
        guard let value = record.content.fields["visits"],
              let saved = try? JSONDecoder().decode([Visit].self, from: Data(value.utf8)),
              saved.map(\.ref) == record.content.links,
              saved.allSatisfy({ $0.scroll.isFinite && $0.zoom.isFinite && $0.zoom > 0 && $0.zoom <= 8 })
        else { return [] }
        return saved
    }
}

enum TextAnchors {
    static func make(_ text: String, range nsRange: NSRange) throws -> Fragment {
        guard nsRange.location >= 0, nsRange.location <= text.utf16.count, nsRange.length > 0,
              nsRange.length <= text.utf16.count - nsRange.location, let range = Range(nsRange, in: text),
              !range.isEmpty, NSRange(range, in: text) == nsRange,
              text[range].utf16.count == nsRange.length,
              text[range].utf16.elementsEqual(text.utf16.dropFirst(nsRange.location).prefix(nsRange.length))
        else { throw LibraryError.invalidAnchor }
        return Fragment(quote: String(text[range]), anchor: .text(
            block: UUID(), utf16: nsRange.location, length: nsRange.length,
            prefix: String(text[..<range.lowerBound].suffix(24)),
            suffix: String(text[range.upperBound...].prefix(24))
        ))
    }

    /// Carry a position forward only when quote and both contexts identify one exact UTF-8 occurrence.
    /// An ambiguous anchor remains resolvable at its original revision.
    static func revised(_ old: Content, text: String) -> Content {
        var result = old
        guard !text.utf8.elementsEqual(old.text.utf8) else { return result }
        if ["indexed", "empty"].contains(old.fields["open.status"]) {
            if var indexed = try? OpenFormats.revising(old, text: text) {
                let remaining = Set(indexed.fragments.map(\.id))
                let unresolved = old.fragments.filter { !remaining.contains($0.id) }.count
                indexed.fields["unresolvedAnchors"] = unresolved > 0 ? String(unresolved) : nil
                return indexed
            }
            // Manual marks or malformed edited source: retain only provable literal anchors.
            // Never present a stale parse or overwrite unknown extension data.
            if (try? OpenFormats.locations(in: old)) != nil { result.payload = nil }
            result.fields["open.status"] = "stale"
        }
        result.text = text
        var unresolved = 0
        result.fragments = old.fragments.compactMap { part in
            guard case let .text(block, _, _, prefix, suffix) = part.anchor else { return part }
            let pattern = prefix + part.quote + suffix
            guard let occurrence = text.range(of: pattern, options: .literal) else {
                unresolved += 1
                return nil
            }
            let next = text.index(after: occurrence.lowerBound)
            guard text.range(of: pattern, options: .literal, range: next..<text.endIndex) == nil else {
                unresolved += 1
                return nil
            }
            let start = text.utf16.distance(from: text.startIndex, to: occurrence.lowerBound) + prefix.utf16.count
            let length = part.quote.utf16.count
            guard let range = Range(NSRange(location: start, length: length), in: text),
                  text[range].utf8.elementsEqual(part.quote.utf8) else {
                unresolved += 1
                return nil
            }
            return Fragment(id: part.id, quote: part.quote, anchor: .text(
                block: block, utf16: start, length: length, prefix: prefix, suffix: suffix
            ))
        }
        result.fields["unresolvedAnchors"] = unresolved > 0 ? String(unresolved) : nil
        return result
    }
}

struct Cue: Identifiable, Equatable, Sendable {
    let id: UUID
    let track: String
    var start: Int
    var end: Int
    var text: String

    init?(_ fragment: Fragment) {
        guard case let .media(start, end, track) = fragment.anchor else { return nil }
        self.id = fragment.id
        self.track = track
        self.start = start
        self.end = end
        self.text = fragment.quote
    }

    init(start: Int = 0, end: Int = 1_000, text: String = "") {
        self.id = UUID()
        self.track = "main"
        self.start = start
        self.end = end
        self.text = text
    }

    var valid: Bool { start >= 0 && end > start && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var fragment: Fragment {
        Fragment(id: id, quote: text, anchor: .media(startMS: start, endMS: end, track: track))
    }
}

extension Workspace {
    func commit(_ changes: [Change], reason: String, request: UUID = UUID()) async throws -> [Record] {
        guard let session else { throw WorkspaceError.missingLibrary }
        let result = try await session.store.commit(changes, reason: reason, request: request)
        session.changed()
        guard self.session === session else { throw WorkspaceError.stale }
        return result
    }

    @discardableResult
    func write(_ change: Change, reason: String, open: Bool = true,
               destination: Destination? = nil, request: UUID = UUID()) async throws -> Record {
        guard let record = try await commit([change], reason: reason, request: request).first else {
            throw LibraryError.invalidCommand
        }
        if open { try await visit(record.ref, reason: reason, as: destination) }
        return record
    }

    func add(_ fragment: Fragment, to record: Record) async throws {
        var content = record.content
        content.fragments.append(fragment)
        let revised = try await write(.revise(base: record.ref, content: content),
                                      reason: tr("Mark excerpt"), open: false)
        try await visit(revised.ref(fragment.id), reason: tr("Mark excerpt"))
    }

    func updateTranscript(_ cues: [Cue], of record: Record, reason: String) async throws {
        guard !cues.isEmpty, cues.allSatisfy(\.valid), ["audio", "video"].contains(record.kind)
        else { throw LibraryError.invalidAnchor }
        var content = TextAnchors.revised(record.content, text: cues.map(\.text).joined(separator: "\n"))
        content.fragments = content.fragments.filter { Cue($0) == nil } + cues.map(\.fragment)
        content.fields["transcript"] = "lifeos.cues/1"
        // The original subtitle payload, if imported, stays intact.
        try await write(.revise(base: record.ref, content: content), reason: reason)
        context.pane = .verification
        context.inspector = true
    }

    func save(_ capture: Capture, title: String, note: String) async throws {
        let body = try capture.content(title: title, note: note)
        let space = try await effectiveSpace(for: capture.links + capture.excluded)
        try await write(.create(kind: capture.type.rawValue, space: space, content: body),
                        reason: capture.title, open: false)
    }

    func effectiveSpace(for refs: [Reference]) async throws -> Space {
        guard let session else { throw WorkspaceError.missingLibrary }
        var scopes = Set<Space>()
        for ref in Set(refs) {
            try Task.checkCancellation()
            let record = try await session.store.read(ref)
            if record.agentExcluded { return .restricted }
            scopes.insert(record.space)
        }
        return scopes.count == 1 ? (scopes.first ?? .personal) : .personal
    }

    func relate(_ source: Reference, to target: Reference, type: String, note: String) async throws {
        guard source != target else { throw LibraryError.invalidLink }
        let space = try await effectiveSpace(for: [source, target])
        let from = await label(for: source)
        let to = await label(for: target)
        let title = "\(from.title.prefix(48)) → \(Kind.predicate(type)) → \(to.title.prefix(48))"
        let content = Content(title: title, text: note, edge: Edge(from: source, to: target, kind: type))
        try await write(.create(kind: "relation", space: space, content: content),
                        reason: tr("Add relation"), open: false)
        context.pane = .outgoing
        context.inspector = true
    }

    func replay(_ record: Record) async throws {
        guard let session, ["trail", "bookmark"].contains(record.kind), let last = record.content.links.last
        else { throw LibraryError.invalidLink }
        let saved = Capture.visits(in: record)
        var restored = NavigationTrail()
        for (index, ref) in record.content.links.enumerated() {
            try Task.checkCancellation()
            _ = try await session.store.excerpt(ref, as: .owner)
            let visit = saved.isEmpty
                ? Visit(ref: ref, view: Destination.library.rawValue, reason: Kind.name(record.kind))
                : saved[index]
            restored.push(visit)
        }
        guard self.session === session, let current = restored.current, current.ref == last
        else { throw WorkspaceError.stale }
        context.navigation = restored
        context.restore(current)
    }

    func restoreVersion(_ record: Record, replacing latest: Record) async throws {
        guard let session else { throw WorkspaceError.missingLibrary }
        let restored = try await session.store.restoreRevision(record.ref, replacing: latest.ref)
        session.changed()
        try await visit(restored.ref, reason: tr("Restore version"))
    }
}
