import Foundation
import LifeCore

/// Host-side continuation token. Never returned to untrusted subjects. It
/// carries no grant, and is useless outside the same frozen selection.
public struct ModuleCheckpoint: Codable, Sendable, Equatable {
    fileprivate let scope: String
    fileprivate let sequence: Int64
}

/// Stable id for consumer deduplication across retries and replay.
public struct ModuleEvent: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let excerpts: [Excerpt]
}

public struct ModuleEventPage: Sendable {
    public let events: [ModuleEvent]
    public let checkpoint: ModuleCheckpoint
    public let caughtUp: Bool
}

extension ExtensionCatalog {
    /// The host constructs approved from a live user grant, never from a model
    /// request. Even a whole-object grant cannot silently substitute a fragment.
    public func invoke(
        module id: String, reference: Reference, approved: [Reference], in library: Library
    ) async throws -> Excerpt {
        do {
            let lease = try grant(id, .readSelection)
            guard approved.count <= 128 else { throw ModuleError.quota }
            guard reference.library == library.id, reference.revision != nil, approved.contains(reference),
                  let excerpt = try? await library.excerpt(reference, as: .selection([reference])),
                  excerpt.kind == lease.current.manifest.kind, excerpt.ref == reference
            else { throw ModuleError.denied }
            guard excerpt.text.utf8.count <= 1_048_576 else { throw ModuleError.quota }
            _ = try grant(id, .readSelection, epoch: lease.epoch)
            try recordAccess(id, .readSelection, allowed: true)
            return excerpt
        } catch {
            try recordAccess(id, .readSelection, allowed: false)
            throw error
        }
    }

    /// Pull-only event replay. The trusted host keeps the checkpoint and
    /// pagination state. Consumers can see only selected Excerpts and cannot
    /// trigger imports or chain other events.
    public func changes(
        module id: String, approved: [Reference], in library: Library,
        after checkpoint: ModuleCheckpoint? = nil, limit: Int = 32
    ) async throws -> ModuleEventPage {
        do {
            let lease = try grant(id, .observeChanges)
            guard (1...128).contains(approved.count), (1...64).contains(limit) else {
                throw ModuleError.quota
            }
            guard approved.allSatisfy({ $0.library == library.id && $0.revision != nil }) else {
                throw ModuleError.denied
            }
            var seen = Set<Reference>()
            let selected = approved.filter { seen.insert($0).inserted }
            let scope = digest(Data(([id, lease.epoch.uuidString] + selected.map { $0.url.absoluteString })
                .joined(separator: "\n").utf8))
            if let checkpoint, checkpoint.scope != scope || checkpoint.sequence < 0 {
                throw ModuleError.invalidCursor
            }
            let targets = Dictionary(grouping: selected, by: \.revision)
            var sequence = checkpoint?.sequence ?? 0
            var events: [ModuleEvent] = []
            var remaining = limit, bytes = 0
            while remaining > 0 {
                try Task.checkCancellation()
                // Bound memory independently of the caller's scan budget.
                let batch = try await library.changes(after: sequence, limit: min(4, remaining))
                _ = try grant(id, .observeChanges, epoch: lease.epoch)
                guard !batch.isEmpty else { break }
                for (position, record) in batch {
                    sequence = position
                    remaining -= 1
                    guard record.kind == lease.current.manifest.kind,
                          let refs = targets[record.revision] else { continue }
                    let excerpts = try await library.search(
                        "", as: .selection(refs), kind: record.kind, limit: refs.count
                    )
                    _ = try grant(id, .observeChanges, epoch: lease.epoch)
                    guard !excerpts.isEmpty else { continue }
                    bytes += excerpts.reduce(0) { $0 + $1.text.utf8.count }
                    guard bytes <= 2_097_152 else { throw ModuleError.quota }
                    events.append(ModuleEvent(id: record.revision, excerpts: excerpts))
                }
            }
            _ = try grant(id, .observeChanges, epoch: lease.epoch)
            try recordAccess(id, .observeChanges, allowed: true)
            return ModuleEventPage(
                events: events, checkpoint: ModuleCheckpoint(scope: scope, sequence: sequence),
                caughtUp: remaining > 0
            )
        } catch {
            try recordAccess(id, .observeChanges, allowed: false)
            throw error
        }
    }
}
