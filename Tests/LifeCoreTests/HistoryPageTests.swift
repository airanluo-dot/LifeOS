import Foundation
import Testing
@testable import LifeCore

@Suite("Owner history · pinned pagination")
struct HistoryPageTests {
    @Test func appendsDoNotDisplacePinnedPagesOrTheirFocus() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let first = try await f.db.commit([
            .create(kind: "note", content: Content(title: "Synthetic"))
        ], reason: "start")[0]
        var versions = [first]
        for i in 1...5 {
            let changes: [Change] = [
                .create(kind: "note", content: Content(title: "Other")),
                .revise(base: versions[i - 1].ref, content: Content(title: "Synthetic", text: String(i)))
            ]
            let revised = try await f.db.commit(changes, reason: "revise")[1]
            versions.append(revised)
        }
        let reader = try Library(inspecting: f.file)
        let start = try await reader.historyPage(first.ref.latest, limit: 2)
        #expect(start.items == [versions[5], versions[4]])
        let focus = try #require(start.next)
        #expect(focus == versions[3].ref)
        let added = try await f.db.commit([
            .revise(base: versions[5].ref, content: Content(title: "New head"))
        ], reason: "another-window")[0]
        let page = try await reader.historyPage(Reference(url: focus.url), limit: 1)
        #expect(page.items == [versions[3]])
        #expect(page.next == versions[2].ref)
        let final = try await reader.historyPage(#require(page.next), limit: 3)
        #expect(final.items == [versions[2], versions[1], first])
        #expect(final.next == nil)
        let pinned = try await reader.historyPage(focus, limit: 1_000)
        #expect(pinned.items == page.items + final.items)
        let all = try await reader.history(first.ref)
        #expect(all == [added] + start.items + page.items + final.items)
    }

    @Test func validatesTheExactRevisionAndFragmentBeforeWalkingBack() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let initial = try await f.db.commit([
            .create(kind: "note", content: Content(title: "A")),
            .create(kind: "note", content: Content(title: "B"))
        ], reason: "create")
        let part = Fragment(quote: "Section", anchor: .node(id: UUID()))
        let second = try await f.db.commit([
            .revise(base: initial[0].ref, content: Content(title: "A", fragments: [part]))
        ], reason: "section")[0]
        let page = try await f.db.historyPage(second.ref(part.id), limit: 1)
        #expect(page.items == [second] && page.next == initial[0].ref)
        for limit in [-1, 0, 1_001, Int.max] {
            await #expect(throws: LibraryError.invalidRange) { try await f.db.historyPage(second.ref, limit: limit) }
        }
        let foreign = Reference(library: UUID(), object: second.id, revision: second.revision)
        await #expect(throws: LibraryError.wrongLibrary) { try await f.db.historyPage(foreign) }
        let mixed = Reference(library: f.db.id, object: initial[1].id, revision: second.revision)
        await #expect(throws: LibraryError.unavailable) { try await f.db.historyPage(mixed) }
        let unpinned = Reference(library: f.db.id, object: second.id, fragment: part.id)
        await #expect(throws: LibraryError.invalidReference) { try await f.db.historyPage(unpinned) }
        await #expect(throws: LibraryError.invalidAnchor) { try await f.db.historyPage(initial[0].ref(part.id)) }
    }

    @Test func oneLargeSnapshotFitsAloneAndStillAdvances() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let a = try await f.db.commit([.create(kind: "note", content: Content(title: "A"))], reason: "start")[0]
        // Six MiB become eight MiB of Base64 before adding the snapshot envelope.
        let content = Content(title: "B", payload: Data(repeating: 0, count: 6 * 1_024 * 1_024))
        let b = try await f.db.commit([.revise(base: a.ref, content: content)], reason: "large")[0]
        let c = try await f.db.commit([.revise(base: b.ref, content: Content(title: "C"))], reason: "small")[0]
        let newest = try await f.db.historyPage(c.ref)
        #expect(newest.items.map(\.ref) == [c.ref])
        #expect(newest.next == b.ref)
        let large = try await f.db.historyPage(b.ref)
        #expect(large.items.map(\.ref) == [b.ref])
        #expect(large.next == a.ref)
        let oldest = try await f.db.historyPage(a.ref)
        #expect(oldest.items == [a] && oldest.next == nil)
    }
}
