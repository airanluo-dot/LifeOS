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
        model.handle(.select(a.ref, extending: false), workspace: workspace)
        model.handle(.select(b.ref, extending: true), workspace: workspace)
        #expect(Set(workspace.activeSelection) == [a.ref, b.ref])
        model.handle(.select(b.ref, extending: true), workspace: workspace)
        #expect(workspace.activeSelection == [a.ref])
        #expect(model.visibleSelection(.worldTree)?.ref == a.ref)
        model.handle(.select(a.ref, extending: true), workspace: workspace)
        #expect(workspace.activeSelection.isEmpty)
        #expect(workspace.focus == nil)
        #expect(model.selected == nil)
        model.handle(.select(a.ref, extending: false), workspace: workspace)
        model.handle(.select(folder.ref, extending: true), workspace: workspace)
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
        model.handle(.select(audio.ref, extending: false), workspace: workspace)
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

    @Test func locatingAnExactRevisionAcrossViewsNeverSubstitutesAnotherVersion() async throws {
        let (root, workspace, session, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try #require(try await session.store.list(kind: "event").first)
        let ref = original.ref
        workspace.collect([ref])
        await workspace.locate(ref, in: .superTimeline)
        let command = try #require(workspace.atlasCommand)
        workspace.atlasCommand = nil
        model.handle(command.action, workspace: workspace)
        #expect(model.visibleSelection(.superTimeline)?.ref == ref)
        #expect(model.timeFrame()?.nodes.contains { $0.item.ref == ref } == true)

        await workspace.locate(ref, in: .worldTree)
        let toTree = try #require(workspace.atlasCommand)
        workspace.atlasCommand = nil
        model.handle(toTree.action, workspace: workspace)
        for _ in 0..<5000 where model.layout?.node(ref.object) == nil { await Task.yield() }
        model.refreshOrder(in: workspace)
        #expect(model.visibleSelection(.worldTree)?.ref == ref)
        #expect(model.layout?.node(ref.object)?.item?.ref == ref)

        var content = original.content
        content.title = "Updated after the visit"
        let edited = try await workspace.write(.revise(base: ref, content: content),
                                                reason: "Do not redirect a fixed link", open: false)
        try await workspace.visit(ref, reason: "The earlier record", as: .library)
        await workspace.locate(ref, in: .superTimeline)
        #expect(workspace.notice != nil)
        #expect(workspace.atlasCommand == nil)
        #expect(workspace.focus == ref)
        #expect(workspace.context.browsing == .library)
        #expect(workspace.selection == [ref])
        workspace.notice = nil
        await workspace.locate(edited.ref, in: .worldTree)
        #expect(workspace.atlasCommand?.action == .locate(edited.ref))
        workspace.closeLibrary()
        #expect(workspace.atlasCommand == nil)
        #expect(workspace.importFolderRequest == nil)
    }

    @Test func compactLayoutKeepsTheEntireSelectedLabelWhenTheInspectorAppears() throws {
        let library = UUID()
        let contents = (0..<12).map { rank in
            AtlasItem(ref: Reference(library: library, object: UUID(), revision: UUID()),
                      title: "Entry \(rank)", kind: "event", occurredMS: 1000, recordedMS: Int64(rank))
        }
        let catalog = try AtlasCatalog(items: contents)
        let model = AtlasModel()
        model.catalog = catalog
        for id in [contents[6].id, contents[7].id] {
            model.size = CGSize(width: 834, height: 481)
            model.state.timeline.fit()
            model.selected = id
            #expect(model.timeFrame()?.nodes.contains { $0.id == id } == true)
            for width in [465, 394, 740, 1260] {
                model.resize(to: CGSize(width: width, height: 481), mode: .superTimeline)
                let frame = try #require(model.timeFrame())
                let node = try #require(frame.nodes.first { $0.id == id })
                #expect(frame.opacity(of: node) == 1)
                #expect(node.rect.minX >= 7 && node.rect.maxX <= CGFloat(width) - 7)
            }
        }
    }

    @Test func timeOrdersUseTheCorrectSnapshotWithOrWithoutFolders() throws {
        let library = UUID()
        func row(_ kind: String, at time: Int64, on date: Int64? = nil) -> AtlasItem {
            AtlasItem(ref: Reference(library: library, object: UUID(), revision: UUID()),
                      title: "Entry", kind: kind, occurredMS: date, recordedMS: time)
        }
        let folder = row("folder", at: 10)
        let a = row("file", at: 20), b = row("file", at: 30)
        let early = row("event", at: 40, on: 0)
        for hasEarly in [true, false] {
            let contents = [folder, b, a] + (hasEarly ? [early] : [])
            let catalog = try AtlasCatalog(items: contents)
            for include in [false, true] {
                for recorded in [false, true] {
                    var state = AtlasState()
                    state.showFoldersInTime = include
                    state.recorded = recorded
                    let axis = catalog.axis(for: state)
                    var expected = (include ? [folder] : []) + [a, b]
                    if hasEarly { expected.insert(early, at: recorded ? expected.count : 0) }
                    #expect(axis.recorded == recorded)
                    #expect(Array(axis.items) == expected)
                    #expect(axis.times == expected.map { recorded ? $0.recordedMS : $0.occurredMS ?? $0.recordedMS })
                    #expect(axis.items.enumerated().allSatisfy { axis.position[$0.element.id] == $0.offset })
                }
            }
        }
    }

    @Test func collectionDuringRefreshKeepsOnlyTheDisplayedRevision() async throws {
        let (root, workspace, session, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let old = try #require(try await session.store.list(kind: "audio").first)
        model.handle(.select(old.ref, extending: false), workspace: workspace)
        var updated = old.content
        updated.title = "Changed in another window"
        let changes = try await session.store.commit([.revise(base: old.ref, content: updated)],
                                                     reason: "Concurrent revision")
        let replacement = try #require(changes.first)
        session.changed()
        #expect(model.visibleSelection(.worldTree)?.ref == old.ref)
        model.handle(.collect(old.ref), workspace: workspace)
        #expect(workspace.selection == [old.ref])
        await model.load(workspace, session: session)
        model.refreshOrder(in: workspace)
        #expect(workspace.selection == [old.ref])
        #expect(!workspace.selection.contains(replacement.ref))
        model.handle(.move(old.ref), workspace: workspace)
        #expect(workspace.prompt == nil)
        #expect(workspace.notice != nil)
        let earlier = try await session.store.original(old.ref)
        #expect(try await session.store.original(replacement.ref) == earlier)
    }

    @Test func immediateKeyboardNavigationWaitsForTheNewFoldedOrder() async throws {
        let (root, workspace, _, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let world = try #require(model.catalog?.world)
        let roots = try #require(world.children[nil])
        guard roots.count > 1 else { Issue.record("Missing sibling folders"); return }
        let first = roots[0], sibling = roots[1]
        let before = model.layoutVersion
        model.handle(.fold(first), workspace: workspace)
        model.handle(.next(1), workspace: workspace)
        for _ in 0..<5000 where model.layoutVersion == before { await Task.yield() }
        model.refreshOrder(in: workspace)
        #expect(model.layout?.node(first)?.folded == true)
        #expect(model.state.collapsed.contains(first))
        #expect(workspace.focus?.object == sibling)
    }

    @Test func everySliderPositionIsContinuousAcrossFitAndWheelZoomCanBeInterrupted() async throws {
        let (root, workspace, _, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let item = try #require(model.catalog?.world.items.first { $0.kind == "audio" })
        for mode in [Destination.worldTree, .superTimeline] {
            workspace.changeDestination(mode)
            model.handle(.fit, workspace: workspace)
            model.handle(.select(item.ref, extending: false), workspace: workspace)
            let atFit = model.sliderPosition(mode)
            if mode == .worldTree { #expect(atFit > 0 && atFit < 1) }
            else { #expect(atFit == 0) }
            var last = -Double.infinity
            for i in 0...128 {
                let p = Double(i) / 128
                model.setSlider(p, workspace: workspace)
                let value = mode == .worldTree ? model.state.tree.exponent : model.state.timeline.zoom
                try #require(abs(model.sliderPosition(mode) - p) < 1e-9)
                try #require(value > last && value.isFinite)
                last = value
            }
            model.handle(.fit, workspace: workspace)
            model.animatesZoom = true
            model.handle(.zoomIn, workspace: workspace)
            model.handle(.zoomIn, workspace: workspace)
            await model.zoomTask?.value
            #expect(model.zoomTask == nil)
            let actual = mode == .worldTree ? model.state.tree.exponent : model.state.timeline.zoom
            #expect(abs(actual - 1) < 1e-9)
            model.handle(.wheelZoom(2.1, CGPoint(x: 100, y: 80)), workspace: workspace)
            let pending = model.zoomTask
            model.setSlider(atFit, workspace: workspace)
            await pending?.value
            #expect(model.zoomTask == nil)
            #expect(abs(model.sliderPosition(mode) - atFit) < 1e-9)
            model.animatesZoom = false
            model.handle(.zoomIn, workspace: workspace)
            #expect(model.zoomTask == nil)
            let reduced = mode == .worldTree ? model.state.tree.exponent : model.state.timeline.zoom
            #expect(abs(reduced - 0.5) < 1e-8)
        }
    }

    @Test func revisitingReusesOnlyTheMatchingSnapshotAndKeepsCamerasLocal() async throws {
        let (root, workspace, session, first) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let audio = try #require(first.catalog?.world.items.first { $0.kind == "audio" })
        let original = try #require(session.atlasMemo.value)
        first.handle(.select(audio.ref, extending: false), workspace: workspace)
        first.handle(.zoom(3.5, CGPoint(x: 72, y: 132)), workspace: workspace)
        let secondWindow = Workspace(shelf: workspace.shelf)
        secondWindow.activate(session)
        secondWindow.changeDestination(.worldTree)
        secondWindow.context.atlas = workspace.context.atlas
        let second = AtlasModel()
        second.size = first.size
        await second.load(secondWindow, session: session)
        second.refreshOrder(in: secondWindow)
        #expect(session.atlasMemo.value === original)
        #expect(first.state.tree != second.state.tree)
        #expect(secondWindow.focus == nil)
        #expect(workspace.focus == audio.ref)
        secondWindow.context.atlas = AtlasState()
        let expanded = AtlasModel()
        expanded.size = first.size
        await expanded.load(secondWindow, session: session)
        #expect((expanded.layout?.nodes.count ?? 0) > (first.layout?.nodes.count ?? 0))
        #expect(first.layout?.nodes.count == original.layout.nodes.count)

        // No OpenLibrary.changed() call. The storage check must detect an external writer.
        let other = try Library(at: session.url.appendingPathComponent("Library.sqlite"))
        let added = try await other.createFolder(title: "Another writer")
        let after = AtlasModel()
        await after.load(secondWindow, session: session)
        #expect(after.layout?.node(added.id)?.item?.ref == added.ref)
        #expect(session.atlasMemo.value?.stamp != original.stamp)
        session.changed()
        #expect(session.atlasMemo.value == nil)
    }

    @Test func multiSelectionUsesTheVisibleOrderAndDoesNotEnumerateOtherReferences() async throws {
        let (root, workspace, _, model) = try await fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let nodes = try #require(model.layout?.nodes.compactMap { $0.item?.ref })
        let chosen = Set([nodes[3], nodes[2], nodes[4]])
        for ref in chosen { model.handle(.select(ref, extending: true), workspace: workspace) }
        #expect(workspace.activeSelection == nodes.filter(chosen.contains))
        workspace.changeDestination(.superTimeline)
        model.state.showFoldersInTime = true
        model.refreshOrder(in: workspace)
        let axis = try #require(model.catalog?.axis(for: model.state))
        let expected = axis.items.map(\.ref).filter(chosen.contains)
        #expect(workspace.activeSelection == expected)
        model.handle(.reverse, workspace: workspace)
        model.refreshOrder(in: workspace)
        #expect(workspace.activeSelection == expected.reversed())
        workspace.changeDestination(.library)
        #expect(workspace.atlasOrder == nil)
    }


    @Test func refreshingThePrimaryRestoresAVisibleMemberAndAnOldFoldCannotOverwriteTheCache() async throws {
        let (dir, workspace, session, active) = try await fixture()
        defer { try? FileManager.default.removeItem(at: dir) }
        let second = Workspace(shelf: workspace.shelf)
        second.activate(session)
        second.changeDestination(.worldTree)
        let slow = AtlasModel()
        slow.size = active.size
        await slow.load(second, session: session)

        let audio = try #require(try await session.store.list(kind: "audio").first)
        let pdf = try #require(try await session.store.list(kind: "pdf").first)
        let parent = try #require(slow.catalog?.world.item(pdf.id)?.parent)
        active.handle(.select(audio.ref, extending: false), workspace: workspace)
        active.handle(.select(pdf.ref, extending: true), workspace: workspace)
        workspace.collect([pdf.ref])
        #expect(workspace.focus == pdf.ref)

        let external = try Library(at: session.url.appendingPathComponent("Library.sqlite"))
        var change = pdf.content
        change.title = "Revision in another connection"
        let updated = try await external.commit([.revise(base: pdf.ref, content: change)], reason: "Rename")[0]
        await active.load(workspace, session: session)
        let latest = try #require(session.atlasMemo.value)
        #expect(workspace.focus == audio.ref)
        #expect(workspace.activeSelection == [audio.ref])
        #expect(active.visibleSelection(.worldTree)?.ref == audio.ref)
        #expect(workspace.selection == [pdf.ref])

        let foreign = Reference(library: UUID(), object: audio.id, revision: audio.revision)
        let mixed = Set([audio.ref, foreign, pdf.ref, updated.ref, pdf.ref(UUID())])
        #expect(Set(workspace.atlasOrder?.sorted(mixed) ?? []) == [audio.ref, updated.ref])
        let token = slow.layoutVersion
        slow.handle(.fold(parent), workspace: second)
        for _ in 0..<5000 where slow.layoutVersion == token { await Task.yield() }
        #expect(slow.layoutVersion > token)
        #expect(session.atlasMemo.value?.stamp == latest.stamp)
        await slow.load(second, session: session)
        #expect(slow.catalog?.world.item(updated.id)?.ref == updated.ref)
        #expect(workspace.selection == [pdf.ref])
    }
}
