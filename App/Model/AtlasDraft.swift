import Foundation
import LifeCore

/// A creation sheet freezes its physical library, destination and (when supplied)
/// exact timeline position. Identifiers survive a retry of the same confirmation.
struct AtlasDraft: Sendable {
    let copy: UUID
    let mode: Destination
    let kind: String
    let parent: AtlasItem?
    let sourceMS: Int64?
    let object = UUID()
    let revision = UUID()
    let request = UUID()

    func applyTime(to body: inout Content, date: Date?, exact: Bool, calendar: Calendar = .current) throws {
        guard exact, date != nil, let instant = sourceMS else {
            try EventDateEditor.apply(date, to: &body, calendar: calendar)
            return
        }
        guard ChronologyRuler.civilRange.contains(instant) else { throw LibraryError.invalidRange }
        body.occurredMS = instant
        body.precision = "millisecond"
        body.timeZone = calendar.timeZone.identifier
        body.uncertaintyMS = nil
    }

    fileprivate func save(_ body: Content, space: Space, in store: Library) async throws -> (Reference, AtlasItem?) {
        guard mode.isSpatial, Kind.writable.contains(kind), parent == nil || mode == .worldTree else {
            throw LibraryError.invalidCommand
        }
        let key = Reference(library: store.id, object: object, revision: revision)
        var edits: [Change] = [.insert(id: object, revision: revision, kind: kind, space: space, content: body)]
        if let parent {
            let folder = try await store.read(parent.ref)
            guard folder.kind == "folder", folder.ref == parent.ref, !folder.content.deleted else {
                throw LibraryError.invalidLink
            }
            var membership = folder.content
            membership.links.append(key)
            edits.append(.revise(base: folder.ref, content: membership))
        }
        // A stale destination rejects the entire transaction, including the new item.
        let records = try await store.commit(edits, reason: "atlas.create", request: request)
        guard records.first?.ref == key else { throw LibraryError.corrupt }
        guard let parent else { return (key, nil) }
        guard let receipt = records.last, receipt.id == parent.id, receipt.previous == parent.ref.revision else {
            throw LibraryError.corrupt
        }
        let target = AtlasItem(ref: receipt.ref, title: receipt.content.title, kind: receipt.kind,
                               space: receipt.space, parent: parent.parent,
                               occurredMS: receipt.content.occurredMS, recordedMS: receipt.recordedMS)
        return (key, target)
    }
}

@MainActor
extension Workspace {
    var focusedFolder: AtlasItem? {
        guard context.browsing == .worldTree, case .tree(_, let destination, let generation) = atlasOrder,
              generation == session?.generation else { return nil }
        return destination
    }

    var hasFolderDestination: Bool {
        guard context.browsing == .worldTree else { return true }
        guard case .tree(_, let destination, let generation) = atlasOrder else { return false }
        return destination == nil || generation == session?.generation
    }

    func requestRecord(_ kind: String, under folder: AtlasItem? = nil, at time: Int64? = nil) {
        guard canSwitch, let session, Kind.writable.contains(kind) else { return }
        let mode = context.browsing
        guard mode.isSpatial else { prompt = Prompt(.edit(nil, kind)); return }
        if let time, mode != .superTimeline || kind != "event" || !ChronologyRuler.civilRange.contains(time) {
            notice = Notice(LibraryError.invalidRange)
            return
        }
        guard hasFolderDestination else {
            notice = Notice(WorkspaceError.stale)
            return
        }
        let draft = AtlasDraft(copy: session.location.id, mode: mode, kind: kind,
                               parent: folder ?? focusedFolder, sourceMS: time)
        prompt = Prompt(.atlasDraft(draft))
    }

    func commitDraft(_ draft: AtlasDraft, body: Content, space: Space) async throws {
        guard let session, session.location.id == draft.copy else { throw WorkspaceError.changedLibrary }
        let (ref, updated) = try await draft.save(body, space: space, in: session.store)
        session.changed()
        guard self.session === session else { throw WorkspaceError.stale }
        // A second shortcut can arrive before the replacement view has been laid out.
        // The parent's new pin comes from this same transaction, not a guess at latest.
        if let updated, case .tree(let layout, let old?, _) = atlasOrder,
           old.ref == draft.parent?.ref || old.ref == updated.ref {
            atlasOrder = .tree(layout, destination: updated, generation: session.generation)
        }
        try await visit(ref, reason: tr("Create item"), as: draft.mode)
        atlasCommand = AtlasCommand(.locate(ref))
    }
}
