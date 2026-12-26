import Foundation
import LifeCore
import Testing
@testable import LifeWorkspace

@Suite("Paged navigation in the diagrams")
@MainActor
struct AtlasMatchTests {
    private func content(_ n: Int) -> [AtlasItem] {
        let library = UUID()
        return (0..<n).map { i in
            AtlasItem(ref: Reference(library: library, object: UUID(), revision: UUID()),
                      title: i.isMultiple(of: 3) ? "Review 复习" : "Class \(i)", kind: "event",
                      occurredMS: Int64(n - i), recordedMS: Int64(i))
        }
    }

    @Test func pagingMatchesDuplicateTitlesWithoutReorderingOrLosingAReference() async throws {
        let rows = content(1361)
        let axis = Chronology(items: rows, recorded: true)
        for reversed in [true, false] {
            let matches = AtlasMatches()
            await matches.restart(in: .timeline(axis, reversed: reversed), matching: "review")
            #expect(matches.rows.count == 100)
            var pages = 1
            while matches.canContinue && pages < 15 {
                await matches.advance()
                pages += 1
            }
            let all = rows.filter { $0.title.contains("复习") }
            #expect(pages == 5)
            #expect(!matches.canContinue)
            #expect(matches.rows == (reversed ? Array(all.reversed()) : all))
            await matches.restart(in: .hierarchy(rows), matching: "Class 1360")
            #expect(matches.rows == [rows[1360]])
            #expect(!matches.canContinue)
        }
    }

    @Test func replacingAndCancellingAQueryRejectsItsOldContinuation() async throws {
        let rows = content(5000)
        let matches = AtlasMatches()
        let source = AtlasMatchSource.hierarchy(rows)
        await matches.restart(in: source, matching: "")
        #expect(matches.rows.count == 100)
        #expect(matches.canContinue)
        let old = Task { await matches.advance() }
        await Task.yield()
        await matches.restart(in: source, matching: "Class 4999")
        await old.value
        #expect(matches.rows == [rows[4999]])
        let task = Task { await matches.restart(in: source, matching: "not a title") }
        await Task.yield()
        matches.cancel()
        await task.value
        #expect(!matches.searching)
        #expect(!matches.canContinue)
        let page = try source.page(matching: "", from: 4900)
        #expect(page.next == nil)
        #expect(page.rows == Array(rows.suffix(100)))
    }
}
