import Foundation
import Testing
import LifeCore

@Suite("Bounded relation inspection")
struct AdjacencyTests {
    @Test func directionsSelfLoopsAndCursorIdentity() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let nodes = try await f.db.commit((0...65).map {
            .create(kind: "note", content: Content(title: String($0)))
        }, reason: "synthetic")
        let hub = nodes[0].ref
        var links = [Change]()
        for (index, item) in nodes.enumerated() {
            let edge = index.isMultiple(of: 2) ? Edge(from: hub, to: item.ref, kind: "mentions")
                : Edge(from: item.ref, to: hub, kind: "cites")
            links.append(.create(kind: "relation", content: Content(title: edge.kind, edge: edge)))
        }
        let inserted = try await f.db.commit(links, reason: "hub")
        var cursor: RelationCursor?, results = [Reference]()
        repeat {
            let page = try await f.db.relationPage(for: hub, cursor: cursor, limit: 5)
            #expect(page.items.count <= 5)
            results += page.items.map(\.ref)
            cursor = page.next
        } while cursor != nil
        #expect(results.count == inserted.count)
        #expect(Set(results) == Set(inserted.map(\.ref)))
        let inbound = try await f.db.relationPage(for: hub, direction: .incoming, limit: 45)
        #expect(inbound.items.count == 34)
        #expect(inbound.next == nil)
        let first = try await f.db.relationPage(for: hub, limit: 4)
        let next = try #require(first.next)
        await #expect(throws: LibraryError.staleCursor) {
            try await f.db.relationPage(for: hub, direction: .outgoing, cursor: next)
        }
        try await f.db.commit([.revise(base: hub, content: Content(title: "changed"))], reason: "edit")
        await #expect(throws: LibraryError.staleCursor) { try await f.db.relationPage(for: hub, cursor: next) }
        let current = try await f.db.latest(hub)
        #expect(try await f.db.relationPage(for: current.ref).items.isEmpty)
        #expect(try await f.db.relationPage(for: hub, limit: 2).items.count == 2)
    }

    @Test func restoredFileHasOneNameAndAcceptsWritesAfterReopen() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try await SampleLibrary.populate(f.db)
        let folder = f.dir.appendingPathComponent("Source")
        let output = f.dir.appendingPathComponent("Restored.sqlite")
        try await f.db.export(to: folder)
        let first = try await Library.restore(from: folder, to: output)
        let attributes = try FileManager.default.attributesOfItem(atPath: output.path)
        #expect((attributes[.referenceCount] as? NSNumber)?.intValue == 1)
        let new = try await first.commit([.create(kind: "note", content: Content(title: "After restore"))],
                                         reason: "edit")[0]
        let next = try Library(at: output)
        #expect(try await next.read(new.ref) == new)
        try await next.rebuild()
        #expect(try await first.check().issueCount == 0)
    }
}
