import Foundation
import Testing
@testable import LifeCore

@Suite("Continuity, least privilege and source analysis")
struct GraphTests {
    private func relation(_ source: Reference, _ target: Reference, _ kind: String = "cites") -> Change {
        .create(kind: "relation", content: Content(title: kind, edge: Edge(from: source, to: target, kind: kind)))
    }

    @Test func breadthFirstResumptionAndSnapshotInvalidation() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let items = try await f.db.commit((0...100).map {
            .create(kind: "note", content: Content(title: "Entry \($0)"))
        }, reason: "nodes")
        let refs = items.map(\.ref)
        var edges = (0..<100).map { relation(refs[$0], refs[$0 + 1]) }
        edges.append(relation(refs[50], refs[1]))
        edges.append(relation(refs[30], refs[100], "topic"))
        let records = try await f.db.commit(edges, reason: "edges")
        let query = GraphQuery(start: refs[0], target: refs[100], direction: .outgoing, kinds: ["cites"], maxDepth: 100)
        var cursor: UUID?, visits = [Reference](), path = [GraphHop]()
        repeat {
            let page = try await f.db.explore(query, cursor: cursor, limit: 9, milliseconds: 1000)
            visits += page.hops.map(\.to)
            cursor = page.cursor
            if let found = page.path { path = found }
        } while cursor != nil
        #expect(visits == Array(refs.dropFirst()))
        #expect(path.count == 100)
        #expect(path.map(\.relation) == Array(records.prefix(100)).map(\.ref))
        let reverse = GraphQuery(start: refs[1], target: refs[0], direction: .incoming)
        let found = try await f.db.explore(reverse)
        #expect(found.path?.first?.reversed == true)
        #expect(found.path?.first?.edge.kind == "cites")
        let grant = Access.selection([refs[0], refs[1], records[0].ref])
        let short = GraphQuery(start: refs[0], direction: .outgoing, maxDepth: 1)
        let ui = try await f.db.explore(short, as: grant)
        let agent = try await f.db.explore(short, as: grant)
        #expect(ui == agent)
        #expect(ui.hops.map(\.to) == [refs[1]])
        let noEdges = try await f.db.explore(short, as: .selection([refs[0], refs[1]]))
        #expect(noEdges.inspected == 0)
        #expect(noEdges.hops.isEmpty)
        let first = try await f.db.explore(query, limit: 1)
        let resume = try #require(first.cursor)
        await #expect(throws: LibraryError.staleCursor) {
            try await f.db.explore(query, as: grant, cursor: resume)
        }
        try await f.db.commit([.create(kind: "note", content: Content(title: "Changed"))], reason: "edit")
        await #expect(throws: LibraryError.staleCursor) { try await f.db.explore(query, cursor: resume) }
        let bounded = try await f.db.explore(GraphQuery(start: refs[0], maxDepth: 80, edgeBudget: 1))
        #expect(bounded.status == .edgeLimit)
        #expect(bounded.inspected == 1)
    }

    @Test func shortDeadlineDoesNotStarveScopedTraversal() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let nodes = try await f.db.commit((0..<22).map {
            .create(kind: "note", content: Content(title: String($0)))
        }, reason: "nodes").map(\.ref)
        let edges = try await f.db.commit(nodes.dropFirst().map { relation(nodes[0], $0) }, reason: "edges").map(\.ref)
        let query = GraphQuery(start: nodes[0], direction: .outgoing, maxDepth: 1)
        var cursor: UUID?
        var seen = Set<Reference>()
        for _ in 0..<48 {
            let page = try await f.db.explore(query, as: .selection(nodes + edges), cursor: cursor,
                                              limit: 10, milliseconds: 1)
            seen.formUnion(page.hops.map(\.to))
            cursor = page.cursor
            if cursor == nil { break }
        }
        #expect(cursor == nil)
        #expect(seen == Set(nodes.dropFirst()))
    }

    @Test func selectionAcrossViewsAndBranches() throws {
        var selection = CollectionState(), trail = NavigationTrail()
        let id = UUID()
        let refs = (0..<30).map { n in
            Reference(library: id, object: UUID(), revision: UUID(), fragment: n.isMultiple(of: 3) ? nil : UUID())
        }
        for i in 0...100 {
            let item = refs[i % 30]
            selection.add(item)
            trail.push(Visit(ref: item, view: ["calendar", "canvas", "reader"][i % 3], reason: "Evidence \(i)",
                             scroll: Double(i), zoom: 1.5, filter: "text", inspector: true))
        }
        #expect(selection.items == refs)
        for _ in 0..<10 { trail.back() }
        let parent = trail.current
        let branch = Visit(ref: refs[19], view: "reader", reason: "Other cause")
        trail.push(branch)
        #expect(trail.back() == parent)
        #expect(trail.branches.count == 2)
        #expect(trail.forward() == branch)
        _ = trail.back()
        let data = try JSONEncoder().encode(trail)
        var decoded = try JSONDecoder().decode(NavigationTrail.self, from: data)
        #expect(decoded.forward(branch: 0)?.scroll == 91)
        while !decoded.branches.isEmpty { decoded.forward() }
        #expect(decoded.path.count == 101)
        #expect(decoded.current?.scroll == 100)
        #expect(decoded.current?.zoom == 1.5)
        selection.move(from: 0, to: 29)
        selection.undo()
        #expect(selection.items == refs)
        selection.redo()
        #expect(selection.items.last == refs[0])
        selection.remove(refs[20])
        selection.combine(refs, using: .union)
        #expect(!selection.items.contains(refs[20]))
        let frozen = try selection.frozen(title: "30 links")
        let restored = try CollectionState(restoring: frozen)
        #expect(restored.items == selection.items)
        #expect(restored.excluded == [refs[20]])
        selection.combine([refs[0], refs[1]], using: .intersection)
        #expect(selection.items == [refs[1], refs[0]])
        selection.combine([refs[1]], using: .difference)
        #expect(selection.items == [refs[0]])
    }

    @Test func commonSourcesCyclesAndLocalizedImpact() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let sample = try await SampleLibrary.populate(f.db)
        let audio = sample[0], claim = sample[4]
        let first = audio.ref(audio.content.fragments[0].id)
        let second = audio.ref(audio.content.fragments[1].id)
        let summaries = try await f.db.commit((0...5).map { i in
            .create(kind: "summary", content: Content(title: "S\(i)"))
        }, reason: "summaries").map(\.ref)
        var changes = [Change]()
        for source in summaries.prefix(3) {
            changes += [relation(source, first), relation(summaries[3], source)]
        }
        changes += [relation(summaries[3], summaries[4]), relation(summaries[4], summaries[3]),
                    relation(summaries[3], summaries[5]), relation(summaries[5], second, "topic")]
        try await f.db.commit(changes, reason: "cyclic evidence")
        let report = try await f.db.evidence(for: summaries[3])
        #expect(report.roots == [first])
        #expect(report.repeatedRoots == [first])
        #expect(report.cycles.count == 1)
        #expect(report.gaps == [summaries[5]])
        #expect(!report.truncated)
        #expect(try await f.db.impacted(by: second) == [claim.ref])
        let impact = try await f.db.impacted(by: first)
        #expect(Set(impact) == Set(summaries.prefix(5)))
        #expect(try await f.db.neighbors(first).count == 3)
        var revision = audio.content
        revision.fragments.reverse()
        try await f.db.commit([.revise(base: audio.ref, content: revision)], reason: "reorder")
        let matched = try await f.db.relocate(second)
        #expect(matched.status == .reliable)
        #expect(matched.candidates.first?.fragment == second.fragment)
        #expect(matched.candidates.first?.revision != second.revision)
        let latest = try await f.db.latest(second)
        revision.fragments = [1, 2].map { i in
            Fragment(quote: "先试两周", anchor: .media(startMS: i * 5, endMS: i * 5 + 2, track: "main"))
        }
        try await f.db.commit([.revise(base: latest.ref, content: revision)], reason: "shift")
        let ambiguous = try await f.db.relocate(second)
        #expect(ambiguous.status == .ambiguous)
        #expect(ambiguous.candidates.count == 2)
        guard case .historical(let excerpt) = await f.db.resolve(second) else {
            Issue.record("The historical reference must remain fixed")
            return
        }
        #expect(excerpt.ref == second)
    }
}
