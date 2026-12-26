import Foundation
import LifeCore

/// Placements have their own identity. Moving a tile changes neither the document nor its citation.
struct BoardLayout: Codable, Equatable, Sendable {
    struct Placement: Codable, Sendable, Identifiable, Equatable {
        let id: UUID
        let ref: Reference
        var x: Double
        var y: Double
        var group: UUID?

        var rect: CGRect { CGRect(x: x, y: y, width: BoardLayout.width, height: BoardLayout.height) }
    }

    static let width: Double = 170
    static let height: Double = 78
    private(set) var nodes: [Placement] = []

    init(record: Record) throws {
        guard record.kind == "canvas" else { throw LibraryError.invalidCommand }
        if let payload = record.content.payload {
            guard record.content.fields["board"] == "1" else { throw LibraryError.unsupportedSchema }
            let saved = try JSONDecoder().decode(Self.self, from: payload)
            guard saved.nodes.map(\.ref) == record.content.links,
                  Set(saved.nodes.map(\.id)).count == saved.nodes.count,
                  saved.nodes.allSatisfy({ (0...100_000).contains($0.x) && (0...100_000).contains($0.y) }) else {
                throw LibraryError.invalidAnchor
            }
            self = saved
        } else {
            add(record.content.links)
        }
    }

    var size: CGSize {
        CGSize(width: max(850, (nodes.map(\.x).max() ?? 0) + Self.width + 64),
               height: max(520, (nodes.map(\.y).max() ?? 0) + Self.height + 64))
    }

    mutating func add(_ refs: [Reference]) {
        for ref in refs {
            let index = nodes.count
            nodes.append(Placement(id: UUID(), ref: ref, x: Double(index % 4) * 193 + 24,
                                   y: Double(index / 4) * 105 + 24))
        }
    }

    func includingGroups(_ set: Set<UUID>) -> Set<UUID> {
        let groups = Set(nodes.filter { set.contains($0.id) }.compactMap(\.group))
        return set.union(nodes.filter { $0.group.map(groups.contains) == true }.map(\.id))
    }

    func selection(intersecting rectangle: CGRect) -> Set<UUID> {
        includingGroups(Set(nodes.filter { rectangle.intersects($0.rect) }.map(\.id)))
    }

    mutating func move(_ ids: Set<UUID>, by delta: CGSize) {
        let moving = includingGroups(ids)
        let selected = nodes.filter { moving.contains($0.id) }
        guard let left = selected.map(\.x).min(), let top = selected.map(\.y).min(),
              let right = selected.map(\.x).max(), let bottom = selected.map(\.y).max() else { return }
        let dx = max(-left, min(100_000 - right, delta.width))
        let dy = max(-top, min(100_000 - bottom, delta.height))
        for i in nodes.indices where moving.contains(nodes[i].id) {
            nodes[i].x += dx
            nodes[i].y += dy
        }
    }

    mutating func align(_ ids: Set<UUID>, horizontally: Bool) {
        let selected = nodes.filter { ids.contains($0.id) }
        guard let top = selected.map(\.y).min(), let left = selected.map(\.x).min() else { return }
        for i in nodes.indices where ids.contains(nodes[i].id) {
            if horizontally { nodes[i].y = top } else { nodes[i].x = left }
        }
    }

    mutating func group(_ ids: Set<UUID>, together: Bool) {
        let group = together ? UUID() : nil
        for i in nodes.indices where ids.contains(nodes[i].id) { nodes[i].group = group }
    }

    mutating func remove(_ ids: Set<UUID>) { nodes.removeAll { ids.contains($0.id) } }

    func updating(_ record: Record) throws -> Content {
        guard record.kind == "canvas", nodes.count <= 10_000 else { throw LibraryError.invalidCommand }
        var content = record.content
        content.fields["board"] = "1"
        content.links = nodes.map(\.ref)
        content.payload = try JSONEncoder().encode(self)
        return content
    }
}
