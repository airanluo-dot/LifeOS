import Foundation
import LifeCore

/// One evictable, owner-only projection per open physical copy. The camera, selection,
/// pan and navigation history stay with each window. No title or path is used as a key.
@MainActor
final class AtlasMemo {
    private let storage = NSCache<NSString, Snapshot>()
    private let current: NSString = "projection"
    private var observed: AtlasStamp?

    final class Snapshot: Sendable {
        let stamp: AtlasStamp
        let catalog: AtlasCatalog
        let layout: WorldTree.Layout
        let collapsed: Set<UUID>

        init(stamp: AtlasStamp, catalog: AtlasCatalog, layout: WorldTree.Layout, collapsed: Set<UUID>) {
            self.stamp = stamp
            self.catalog = catalog
            self.layout = layout
            self.collapsed = collapsed
        }
    }

    var value: Snapshot? { storage.object(forKey: current) }
    /// Only a fresh SQLite read can advance the shared stamp. A slow fold in a
    /// different window must never replace a newer projection with its old rows.
    func observe(_ stamp: AtlasStamp) {
        if observed != stamp { storage.removeAllObjects() }
        observed = stamp
    }

    func store(_ snapshot: Snapshot) {
        guard snapshot.stamp == observed else { return }
        storage.setObject(snapshot, forKey: current)
    }

    func clear() {
        observed = nil
        storage.removeAllObjects()
    }
}

/// Reuse the projection's position map instead of materializing every reference on the
/// main actor just to order the few records selected by the owner.
enum AtlasOrder: Sendable {
    case tree(WorldTree.Layout, destination: AtlasItem?, generation: Int)
    case timeline(Chronology, reversed: Bool)

    var mode: Destination {
        switch self {
        case .tree: .worldTree
        case .timeline: .superTimeline
        }
    }

    private func position(_ ref: Reference) -> Int? {
        switch self {
        case .tree(let layout, _, _):
            guard let rank = layout.lookup[ref.object], layout.nodes[rank].item?.ref == ref else { return nil }
            return rank
        case .timeline(let axis, let reversed):
            guard let rank = axis.position[ref.object], axis.items[rank].ref == ref else { return nil }
            return reversed ? axis.items.count - 1 - rank : rank
        }
    }

    func sorted(_ selection: Set<Reference>) -> [Reference] {
        selection.compactMap { ref in position(ref).map { ($0, ref) } }
            .sorted { $0.0 < $1.0 }.map(\.1)
    }
}
