import Foundation

public struct CollectionState: Codable, Equatable, Sendable {
    private struct Snapshot: Codable, Equatable, Sendable {
        var items: [Reference] = []
        var excluded: [Reference] = []
    }
    private var snapshot = Snapshot()
    private var past: [Snapshot] = []
    private var future: [Snapshot] = []
    public init() {}
    public var items: [Reference] { snapshot.items }
    public var excluded: [Reference] { snapshot.excluded }
    public var canUndo: Bool { !past.isEmpty }
    public var canRedo: Bool { !future.isEmpty }

    private mutating func change(_ next: Snapshot) {
        guard next != snapshot else { return }
        past.append(snapshot)
        if past.count > 128 { past.removeFirst() }
        snapshot = next
        future.removeAll()
    }

    public mutating func add(_ ref: Reference) {
        guard ref.revision != nil, !items.contains(ref), (items.first ?? excluded.first).map({ $0.library == ref.library }) ?? true
        else { return }
        change(Snapshot(items: items + [ref], excluded: excluded.filter { $0 != ref }))
    }

    public mutating func remove(_ ref: Reference) {
        guard items.contains(ref) else { return }
        change(Snapshot(items: items.filter { $0 != ref }, excluded: excluded + [ref]))
    }

    public mutating func move(from: Int, to: Int) {
        guard items.indices.contains(from), (0...items.count).contains(to) else { return }
        var next = snapshot
        let item = next.items.remove(at: from)
        next.items.insert(item, at: min(to, next.items.count))
        change(next)
    }

    public mutating func clear() { change(Snapshot()) }
    public mutating func undo() {
        guard let previous = past.popLast() else { return }
        future.append(snapshot)
        snapshot = previous
    }
    public mutating func redo() {
        guard let next = future.popLast() else { return }
        past.append(snapshot)
        snapshot = next
    }

    public enum Operation: Sendable { case union, intersection, difference }
    public mutating func combine(_ refs: [Reference], using operation: Operation) {
        let pool = Set(refs)
        switch operation {
        case .union:
            var next = snapshot, seen = Set(items + excluded)
            let library = items.first?.library ?? excluded.first?.library ?? refs.first?.library
            for ref in refs where ref.revision != nil && ref.library == library && seen.insert(ref).inserted {
                next.items.append(ref)
            }
            change(next)
        case .intersection, .difference:
            var next = snapshot
            let drop = items.filter { pool.contains($0) == (operation == .difference) }
            let removed = Set(drop)
            next.items.removeAll(where: removed.contains)
            next.excluded.append(contentsOf: drop)
            change(next)
        }
    }

    /// A saved snapshot contains no hidden undo history.
    public func frozen(title: String) throws -> Content {
        Content(title: title, links: items, fields: ["selection": "1"], payload: try LifeCore.encode(snapshot))
    }

    public init(restoring content: Content) throws {
        let value: Snapshot
        if content.fields["selection"] == "1", let data = content.payload {
            value = try JSONDecoder().decode(Snapshot.self, from: data)
        } else { value = Snapshot(items: content.links) }
        let all = value.items + value.excluded
        guard value.items == content.links, Set(all).count == all.count, Set(all.map(\.library)).count <= 1,
              all.allSatisfy({ $0.revision != nil }) else { throw LibraryError.invalidReference }
        snapshot = value
    }
}

public struct Visit: Codable, Equatable, Sendable {
    public var ref: Reference
    public var view: String
    public var reason: String
    public var scroll: Double
    public var zoom: Double
    public var filter: String
    public var inspector: Bool
    public init(ref: Reference, view: String, reason: String = "", scroll: Double = 0, zoom: Double = 1,
                filter: String = "", inspector: Bool = false) {
        self.ref = ref
        self.view = view
        self.reason = reason
        self.scroll = scroll
        self.zoom = zoom
        self.filter = filter
        self.inspector = inspector
    }
}

/// A flat tree of visits, not objects. Back + push preserves the original forward branch.
public struct NavigationTrail: Codable, Equatable, Sendable {
    private struct Step: Codable, Equatable, Sendable {
        var visit: Visit
        let parent: Int?
        var children: [Int] = []
        var recent: Int?
    }
    private var steps: [Step] = []
    private var cursor: Int?
    public init() {}

    public var current: Visit? { cursor.map { steps[$0].visit } }
    public var canBack: Bool { cursor.flatMap { steps[$0].parent } != nil }
    public var branches: [Visit] { cursor.map { steps[$0].children.map { steps[$0].visit } } ?? [] }
    public var path: [Visit] {
        var result: [Visit] = [], position = cursor
        while let i = position {
            result.append(steps[i].visit)
            position = steps[i].parent
        }
        return result.reversed()
    }

    public mutating func push(_ visit: Visit) {
        let next = steps.count
        if let cursor {
            steps[cursor].children.append(next)
            steps[cursor].recent = next
        }
        steps.append(Step(visit: visit, parent: cursor))
        cursor = next
    }

    public mutating func update(_ visit: Visit) {
        if let cursor, steps[cursor].visit.ref == visit.ref { steps[cursor].visit = visit }
    }

    @discardableResult
    public mutating func back() -> Visit? {
        guard let current = cursor, let parent = steps[current].parent else { return nil }
        steps[parent].recent = current
        cursor = parent
        return steps[parent].visit
    }

    @discardableResult
    public mutating func forward(branch: Int? = nil) -> Visit? {
        guard let position = cursor else { return nil }
        if let branch {
            guard steps[position].children.indices.contains(branch) else { return nil }
            let next = steps[position].children[branch]
            steps[position].recent = next
        }
        guard let next = steps[position].recent else { return nil }
        cursor = next
        return steps[next].visit
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        steps = try values.decode([Step].self, forKey: .steps)
        cursor = try values.decodeIfPresent(Int.self, forKey: .cursor)
        guard cursor.map(steps.indices.contains) ?? steps.isEmpty else { throw LibraryError.malformed }
        var seen = Set<Int>()
        for (i, step) in steps.enumerated() {
            guard (i == 0 ? step.parent == nil : seen.contains(i)),
                  step.recent.map(step.children.contains) ?? step.children.isEmpty else { throw LibraryError.malformed }
            for child in step.children {
                guard child > i, steps.indices.contains(child), steps[child].parent == i, seen.insert(child).inserted
                else { throw LibraryError.malformed }
            }
        }
    }
}

extension Record {
    /// Exclusions travel with a selection for recovery, never as an Agent input or an inferred dependency.
    func archiveTargets() throws -> [Reference] {
        var result = content.targets
        if kind == "selection", content.fields["selection"] == "1" {
            guard content.payload != nil else { throw LibraryError.malformed }
            result += try CollectionState(restoring: content).excluded
        }
        return result
    }
}
