import Foundation
import Testing
@testable import LifeCore

@Suite("Stable selection and search")
struct SearchTests {
    @Test func dynamicAndFrozenResultsAreSeparateAndScoped() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let expression = try SavedSearch(query: "周三", kind: "note")
        let data = try await f.db.commit([.create(kind: "note", content: Content(title: "A", text: "周三学习")),
                                         .create(kind: "note", space: .restricted,
                                                 content: Content(title: "B", text: "周三晚餐")),
                                         expression.bookmark(title: "Schedule")], reason: "seed")
        let loaded = try SavedSearch(bookmark: data[2])
        #expect(loaded == expression)
        let truncated = try await f.db.evaluate(loaded, as: .owner, maximum: 1)
        #expect(truncated.hasMore)
        #expect(throws: LibraryError.tooLarge) { try truncated.frozen() }
        let limited = try await f.db.evaluate(loaded, as: .selection(data.map(\.ref)))
        #expect(limited.results.map(\.ref) == [data[0].ref])
        let fixed = try await f.db.evaluate(loaded, as: .owner).frozen()
        #expect(fixed.items == [data[1].ref, data[0].ref])
        let revision = try await f.db.commit([.revise(base: data[0].ref,
                                    content: Content(title: "A", text: "周六学习"))], reason: "change")[0]
        #expect(try await f.db.evaluate(loaded, as: .owner).results.map(\.ref) == [data[1].ref])
        let original = try await f.db.read(fixed.items[1])
        #expect(original == data[0])
        #expect(try await f.db.search("六").first?.ref == revision.ref)
        #expect(try await f.db.search("周六").first?.ref == revision.ref)
        let raw = try Database(url: f.file)
        try raw.run("DELETE FROM glyphs")
        #expect(try await f.db.check().issues.contains { $0.code == "index.search" })
        try await f.db.rebuild()
        #expect(try await f.db.check().issueCount == 0)
        #expect(try await f.db.search("六周").isEmpty)
        #expect(try await f.db.search("周周").isEmpty)
        try await f.db.rebuild()
        #expect(try await f.db.search("周六").first?.ref == revision.ref)
    }

    @Test func indexRebuildKeepsAdjacentPagesAndAnchorOrder() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let drafts = (0..<36).map { i in
            Change.create(kind: "audio", content: Content(title: "Audio \(i)", text: "先试两周", fragments: [
                Fragment(quote: "先试两周", anchor: .media(startMS: 18000, endMS: 24000, track: "main")),
                Fragment(quote: "先试两周", anchor: .media(startMS: 75000, endMS: 80000, track: "main"))
            ]))
        }
        try await f.db.commit(drafts, reason: "dense")
        let first = try await f.db.search("先试两周", limit: 50)
        let next = try await f.db.search("先试两周", limit: 50, offset: 50)
        let remaining = try await f.db.search("先试两周", limit: 50, offset: 100)
        let all = first + next + remaining
        #expect(Set(all.map(\.ref)).count == 108)
        #expect(try await f.db.search("先试", limit: 150) == all)
        try await f.db.rebuild()
        #expect(try await f.db.search("先试两周", limit: 150) == all)
        #expect(try await f.db.search("先", limit: 150) == all)
    }
}
