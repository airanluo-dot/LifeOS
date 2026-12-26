import Foundation
import Testing
import LifeCore
@testable import LifeWorkspace

@Suite("Continuity between visual modes and the reader")
@MainActor
struct AtlasInteractionTests {
    private func fixture() async throws -> (URL, Workspace, OpenLibrary, AtlasModel) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let shelf = LibraryShelf(root: root)
        let store = try await shelf.create(name: "Atlas Test", sample: true)
        let log = try await AtlasSample.organize(store.store)
        let workspace = Workspace(shelf: shelf)
        workspace.activate(store)
        workspace.changeDestination(.worldTree)
        var state = AtlasState()
        state.collapsed.insert(log)
        workspace.context.atlas = state
        let model = AtlasModel()
        model.size = CGSize(width: 940, height: 590)
        await model.load(workspace, session: store)
        model.refreshOrder(in: workspace)
        return (root, workspace, store, model)
    }

    @Test func deselectionNeverCollectsThePreviousItem() async throws {
        let (dir, workspace, _, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let items = try #require(model.catalog?.world.items)
        let a = try #require(items.first { $0.kind == "audio" })
        let b = try #require(items.first { $0.kind == "pdf" })
        let folder = try #require(items.first { $0.kind == "folder" })
        model.handle(.select(a.id, extending: false), workspace: workspace)
        model.handle(.select(b.id, extending: true), workspace: workspace)
        #expect(Set(workspace.activeSelection) == [a.ref, b.ref])
        model.handle(.select(b.id, extending: true), workspace: workspace)
        #expect(workspace.activeSelection == [a.ref])
        #expect(model.visibleSelection(.worldTree)?.ref == a.ref)
        model.handle(.select(a.id, extending: true), workspace: workspace)
        #expect(workspace.activeSelection.isEmpty)
        #expect(workspace.focus == nil)
        #expect(model.selected == nil)
        model.handle(.select(a.id, extending: false), workspace: workspace)
        model.handle(.select(folder.id, extending: true), workspace: workspace)
        workspace.collect([b.ref])
        workspace.changeDestination(.superTimeline)
        model.refreshOrder(in: workspace)
        #expect(workspace.context.listSelection == [a.ref])
        #expect(workspace.activeSelection == [a.ref])
        #expect(workspace.focus == a.ref)
        #expect(workspace.selection == [b.ref])
    }

    @Test func oldLinksOpenInTheReaderAndReturnToTheSameCamera() async throws {
        let (dir, workspace, session, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let audio = try #require(try await session.store.list(kind: "audio").first)
        let clip = audio.ref(audio.content.fragments[1].id)
        model.handle(.select(audio.id, extending: false), workspace: workspace)
        model.handle(.zoom(1.98253, CGPoint(x: 154, y: 123)), workspace: workspace)
        model.handle(.pan(CGSize(width: 77.5, height: 113)), workspace: workspace)
        workspace.context.atlas = model.state
        workspace.collect([clip])
        try await workspace.visit(clip, reason: "Evidence")
        #expect(workspace.context.browsing == .library)
        #expect(workspace.focus == clip)
        workspace.back()
        #expect(workspace.context.browsing == .worldTree)
        #expect(workspace.focus == audio.ref)
        #expect(workspace.context.atlas == model.state)
        #expect(workspace.selection == [clip])
        workspace.changeDestination(.superTimeline)
        model.handle(.reveal(audio.id), workspace: workspace)
        let start = model.sliderPosition(.superTimeline)
        model.setSlider(0.127, workspace: workspace)
        let intermediate = model.sliderPosition(.superTimeline)
        model.setSlider(0.164, workspace: workspace)
        #expect(start < intermediate)
        #expect(abs(intermediate - 0.127) < 1e-8)
        #expect(abs(model.sliderPosition(.superTimeline) - 0.164) < 1e-8)
        model.handle(.fit, workspace: workspace)
        #expect(model.state.timeline.zoom == 0)
    }

    @Test func completingAMoveBeforeRefreshDoesNotLoseTheReveal() async throws {
        let (dir, workspace, session, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let world = try #require(model.catalog?.world)
        let group = try #require(world.items.first { $0.kind == "folder" })
        model.state.focus(group.id, in: world)
        try await workspace.commitFolder(.new(parent: nil, grouping: []), title: "A second root",
                                         target: nil, space: .personal, in: session, snapshot: world)
        let ref = try #require(workspace.focus)
        let queued = try #require(workspace.atlasCommand)
        workspace.atlasCommand = nil
        model.handle(queued.action, workspace: workspace)
        await model.load(workspace, session: session)
        model.refreshOrder(in: workspace)
        for _ in 0..<5000 where model.layout?.node(ref.object) == nil { await Task.yield() }
        model.refreshOrder(in: workspace)
        #expect(model.state.scope == nil)
        #expect(model.layout?.node(ref.object)?.item?.ref == ref)
        #expect(model.visibleSelection(.worldTree)?.id == ref.object)
    }

    @Test func selectedOuterLaneSurvivesWindowResize() throws {
        let library = UUID()
        let items = (0..<12_000).map { i in
            AtlasItem(ref: Reference(library: library, object: UUID(), revision: UUID()),
                      title: "Event \(i)", kind: "event", occurredMS: 1_000, recordedMS: Int64(i))
        }
        let atlas = try AtlasCatalog(items: items)
        let model = AtlasModel()
        model.catalog = atlas
        model.size = CGSize(width: 1024, height: 590)
        let target = items[11_999].id
        model.selected = target
        model.state.timeline.center(on: target, in: model.size, axis: atlas.events, card: model.axisCard())
        #expect(model.timeFrame()?.nodes.contains { $0.id == target } == true)
        model.resize(to: CGSize(width: 700, height: 475), mode: .superTimeline)
        #expect(model.timeFrame()?.nodes.contains { $0.id == target } == true)
        model.resize(to: CGSize(width: 1700, height: 900), mode: .superTimeline)
        #expect(model.timeFrame()?.nodes.contains { $0.id == target } == true)
    }

    @Test func calendarTicksRespectMonthBoundariesAndDaylightSaving() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        func time(_ year: Int, _ month: Int, _ day: Int) throws -> Int64 {
            let d = try #require(calendar.date(from: DateComponents(year: year, month: month, day: day)))
            return Int64((d.timeIntervalSince1970 * 1000).rounded())
        }
        let year = ChronologyRuler.marks(start: try time(2026, 1, 1), end: try time(2026, 12, 31),
                                        unit: 81 / (30 * 86_400_000), calendar: calendar)
        #expect(year.count == 12)
        #expect(year.allSatisfy { calendar.component(.day, from: $0.time.instant) == 1 })
        let days = ChronologyRuler.marks(start: try time(2026, 3, 7), end: try time(2026, 3, 10),
                                        unit: 90 / 86_400_000, calendar: calendar)
        try #require(days.count == 4)
        #expect(days[2].time - days[1].time == 23 * 3_600_000)
        #expect(days.allSatisfy { calendar.component(.hour, from: $0.time.instant) == 0 })
        let boundary = ChronologyRuler.marks(start: .min, end: .max, unit: 2e-17)
        #expect(!boundary.isEmpty && boundary.count < 256)
        var content = Content(title: "Undated")
        #expect(!EventDateEditor.hasDate(content, kind: "event"))
        #expect(EventDateEditor.hasDate(nil, kind: "event"))
        try EventDateEditor.apply(Date(timeIntervalSince1970: 1000.14), to: &content, calendar: calendar)
        #expect(content.occurredMS == 960_000)
        #expect(content.precision == "minute")
        try EventDateEditor.apply(nil, to: &content, calendar: calendar)
        #expect(content.precision == nil && content.occurredMS == nil && content.timeZone == nil)
    }
}
