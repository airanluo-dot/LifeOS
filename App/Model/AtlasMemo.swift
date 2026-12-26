import Foundation
import LifeCore

/// One evictable, owner-only projection per open physical copy. The camera, selection,
/// pan and navigation history stay with each window. No title or path is used as a key.
@MainActor
final class AtlasMemo {
    private let storage = NSCache<NSString, Snapshot>()
    private let current: NSString = "projection"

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
    func store(_ snapshot: Snapshot) { storage.setObject(snapshot, forKey: current) }
    func clear() { storage.removeAllObjects() }
}

/// Reuse the projection's position map instead of materializing every reference on the
/// main actor just to order the few records selected by the owner.
struct AtlasOrder: Sendable {
    let mode: Destination
    let rank: [UUID: Int]
    let reversed: Bool

    func sorted(_ selection: Set<Reference>) -> [Reference] {
        selection.compactMap { ref in rank[ref.object].map { ($0, ref) } }
            .sorted { reversed ? $0.0 > $1.0 : $0.0 < $1.0 }
            .map(\.1)
    }
}
