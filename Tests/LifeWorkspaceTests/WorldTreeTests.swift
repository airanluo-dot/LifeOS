import Foundation
import Testing
import LifeCore
@testable import LifeWorkspace

@Suite("World Tree vector layout and navigation")
struct WorldTreeTests {
    private let library = UUID()
    private func item(_ kind: String = "note", parent: UUID? = nil, id: UUID = UUID()) -> AtlasItem {
        AtlasItem(ref: Reference(library: library, object: id, revision: UUID()),
                  title: "Same filename", kind: kind, parent: parent, recordedMS: 1200)
    }

    @Test func relationshipsAreStableAndFoldersCanBeScoped() throws {
        let a = item("folder"), b = item("folder", parent: a.id)
        let c = item(parent: b.id), d = item(parent: a.id), e = item("folder")
        let world = try WorldTree([d, c, b, a, e])
        let full = try world.layout()
        #expect(full.nodes.count == 6)
        #expect(full.node(c.id)?.depth == 3)
        #expect(full.node(d.id)?.parent == full.lookup[a.id])
        #expect(full.node(b.id)?.parent == full.lookup[a.id])
        #expect(full.node(c.id)?.parent == full.lookup[b.id])
        #expect(full.node(e.id)?.descendants == 0)
        #expect(world.ancestors(of: c.id).map(\.id) == [a.id, b.id])
        #expect(world.descendants[a.id] == 3)
        let branch = try world.layout(scope: b.id)
        #expect(branch.nodes.compactMap(\.item) == [b, c])
        let folded = try world.layout(collapsed: [b.id])
        #expect(folded.node(c.id) == nil)
        #expect(folded.node(b.id)?.folded == true)
        var state = AtlasState()
        state.collapsed.insert(a.id)
        state.focus(e.id, in: world)
        state.reveal(c.id, in: world)
        #expect(state.collapsed.isEmpty)
        #expect(state.scope == nil)
        #expect(try world.layout(scope: state.scope, collapsed: state.collapsed).node(c.id)?.center == full.node(c.id)?.center)
    }

    @Test func invalidHierarchyNeverLoopsOrPromotesAnOrphan() throws {
        let a = UUID(), b = UUID()
        #expect(throws: LibraryError.invalidLink) {
            try WorldTree([item("folder", parent: a, id: b), item("folder", parent: b, id: a)])
        }
        #expect(throws: LibraryError.invalidLink) { try WorldTree([item(parent: UUID())]) }
        #expect(throws: LibraryError.corrupt) { try WorldTree([item(id: a), item(id: a)]) }
        #expect(throws: LibraryError.corrupt) { try WorldTree([item(id: a), item(parent: a)]) }
        let empty = try WorldTree([]).layout()
        #expect(empty.nodes.count == 1)
        #expect(empty.bounds.width > 0)
    }

    @Test func broadCrownAndThousandsOfNestedLevelsRemainAddressable() throws {
        let parent = item("folder")
        let rows = [parent] + (0..<1200).map { _ in item(parent: parent.id) }
        let snapshot = try WorldTree(rows)
        let layout = try snapshot.layout()
        #expect(layout.nodes.count == rows.count + 1)
        let ordered = layout.nodes.sorted { $0.rect.minY < $1.rect.minY }
        for i in ordered.indices {
            let rect = ordered[i].rect
            for j in (i + 1)..<ordered.count {
                if ordered[j].rect.minY >= rect.maxY { break }
                try #require(!rect.intersects(ordered[j].rect))
            }
        }
        var ids = [AtlasItem]()
        for _ in 0..<4096 { ids.append(item("folder", parent: ids.last?.id)) }
        let deep = try WorldTree(ids)
        let branch = try deep.layout()
        let last = try #require(ids.last)
        #expect(branch.node(last.id)?.depth == 4096)
        #expect(deep.ancestors(of: last.id).count == 4095)
        let size = CGSize(width: 855, height: 420)
        var camera = TreeViewport()
        camera.reveal(try #require(branch.node(last.id)), in: size, on: branch)
        let range = camera.rect(in: size, on: branch)
        let visible = branch.visible(in: range, scale: camera.scale(in: size, for: branch))
        #expect(visible.contains(4096))
        #expect(visible.count < 10)
        #expect(branch.edges(through: range).contains(4096))
    }

    @Test func mixedWideFoldersNeverFlattenIntoASingleStrip() throws {
        let parent = item("folder")
        let rows = (0..<10_000).map { _ in item() }
        let arranged = try WorldTree(rows + [parent, item(parent: parent.id)]).layout()
        let room = CGSize(width: 940, height: 590)
        var camera = TreeViewport()
        let scale = camera.scale(in: room, for: arranged)
        let full = camera.rect(in: room, on: arranged)
        #expect(arranged.bounds.height * scale > 280)
        #expect(arranged.visible(in: full, scale: scale).count == arranged.nodes.count)
        #expect(Set(arranged.edges(through: full)).count == arranged.nodes.count - 1)
        camera.reveal(arranged.nodes[0], in: room, on: arranged)
        #expect(arranged.edges(through: camera.rect(in: room, on: arranged)).count < 512)
    }

    @Test func arbitraryFractionalScaleKeepsThePointerOverTheSameContent() throws {
        let world = try WorldTree((0..<35).map { _ in item() })
        let layout = try world.layout()
        let size = CGSize(width: 997, height: 534)
        var camera = TreeViewport()
        let anchor = CGPoint(x: 336.125, y: 211.75)
        let original = camera.document(anchor, in: size, on: layout)
        var previous = camera.scale(in: size, for: layout)
        for _ in 0..<101 {
            camera.magnify(by: 1.001, at: anchor, in: size, on: layout)
            let next = camera.scale(in: size, for: layout)
            try #require(next > previous && abs(next / previous - 1.001) < 1e-12)
            previous = next
        }
        let projected = camera.screen(original, in: size, on: layout)
        #expect(abs(projected.x - anchor.x) < 1e-8)
        #expect(abs(projected.y - anchor.y) < 1e-8)
        camera.magnify(by: 1e6, at: anchor, in: size, on: layout)
        #expect(camera.scale(in: size, for: layout) > 100_000)
        let snapshot = camera
        camera.magnify(by: .nan, at: anchor, in: size, on: layout)
        camera.magnify(by: -1, at: anchor, in: size, on: layout)
        #expect(camera == snapshot)
        camera.pan(by: CGSize(width: 72, height: -33), in: size, on: layout)
        let afterPan = camera.screen(original, in: size, on: layout)
        #expect(abs(afterPan.x - anchor.x - 72) < 1e-5)
        #expect(abs(afterPan.y - anchor.y + 33) < 1e-5)
        camera.fit()
        #expect(camera == TreeViewport())
        #expect(camera.rect(in: size, on: layout).contains(layout.bounds))
    }

    @Test func earlierWindowDataStillDecodesAndEachWindowRetainsItsOwnLenses() throws {
        var first = WindowContext()
        #expect(first.atlas == nil)
        let old = try JSONEncoder().encode(first)
        let legacy = try JSONDecoder().decode(WindowContext.self, from: old)
        #expect(legacy.atlas == nil)
        let id = UUID()
        var state = AtlasState()
        state.tree.exponent = 5.1234
        state.tree.center = CGPoint(x: 1.125, y: 18)
        state.scope = id
        state.collapsed.insert(UUID())
        state.timeline.zoom = 2.812
        state.timeline.reversed = true
        state.timeline.offsetX = -183.75
        state.timeline.seek(to: Int64.max - 1000)
        first.atlas = state
        first.destination = .superTimeline
        let restored = try JSONDecoder().decode(WindowContext.self, from: JSONEncoder().encode(first))
        #expect(restored.atlas == state)
        #expect(restored.destination == .superTimeline)
        #expect(legacy.atlas == nil)
    }

    @Test func tinyDotsDoNotHavePhantomFolderControls() throws {
        let folder = item("folder")
        let rows = [folder, item(parent: folder.id)] + (0..<20).map { _ in item() }
        let layout = try WorldTree(rows).layout()
        let node = try #require(layout.node(folder.id))
        let toggle = CGPoint(x: node.rect.maxX - 12, y: node.rect.midY)
        #expect(layout.hit(toggle, scale: 1, selected: [])?.disclosure == true)
        #expect(layout.hit(toggle, scale: 0.2, selected: []) == nil)
        let hit = try #require(layout.hit(node.center, scale: 0.2, selected: []))
        #expect(hit.item.ref == folder.ref && !hit.disclosure)
        let nearby = CGPoint(x: node.center.x + 20, y: node.center.y)
        #expect(layout.hit(nearby, scale: 0.2, selected: []) == nil)
        #expect(layout.hit(nearby, scale: 0.2, selected: [folder.id])?.item.ref == folder.ref)
        #expect(layout.hit(.zero, scale: .nan, selected: []) == nil)
    }

    @Test func moderateFanoutAtManyDepthsGrowsInBothDimensions() throws {
        var objects = [AtlasItem]()
        var parents: [UUID?] = [nil]
        for depth in 0..<4 {
            var next: [UUID?] = []
            for parent in parents {
                for _ in 0..<6 {
                    let record = item(depth == 3 ? "file" : "folder", parent: parent)
                    objects.append(record)
                    next.append(record.id)
                }
            }
            parents = next
        }
        let layout = try WorldTree(objects).layout()
        let ratio = layout.bounds.width / layout.bounds.height
        #expect(layout.nodes.count == 1555)
        #expect(ratio > 0.45 && ratio < 4)
        let byRow = layout.nodes.sorted { $0.rect.minY < $1.rect.minY }
        for i in byRow.indices {
            let rect = byRow[i].rect.insetBy(dx: -4, dy: -4)
            for j in (i + 1)..<byRow.count {
                if byRow[j].rect.minY >= rect.maxY { break }
                if byRow[j].rect.intersects(rect) { Issue.record("Subtree overlap"); return }
            }
        }
    }

    @Test func aConnectorCrossingTheViewportRetainsItsRouteAtOverviewScale() throws {
        let parent = item("folder")
        var rows = [parent] + (0..<127).map { _ in item() }
        var ancestor = parent.id
        for _ in 0..<900 {
            let next = item("folder", parent: ancestor)
            rows.append(next)
            ancestor = next.id
        }
        let layout = try WorldTree(rows).layout()
        let key = try #require(layout.longEdges.first)
        let node = layout.nodes[key]
        let x = try #require(node.spineX)
        let y = (node.center.y + (try #require(node.continuationY))) / 2
        let slice = CGRect(x: x - 80, y: y - 500, width: 160, height: 1000)
        let visible = layout.visible(in: slice, scale: 0.02)
        #expect(!visible.contains(key))
        #expect(layout.overviewEdges(in: slice, visible: visible, active: []).contains(key))
    }

    @Test func samplingUsesTheSameRepresentativeOnPanAndHit() throws {
        let material = (0..<14_000).map { _ in item() }
        let layout = try WorldTree(material).layout()
        let full = layout.bounds
        for scale in [0.029, 0.013, 0.004, 0.001] {
            let points = layout.visible(in: full, scale: scale)
            let part = full.insetBy(dx: full.width * 0.3, dy: full.height * 0.2)
            let inner = layout.visible(in: part, scale: scale)
            #expect(Set(inner).isSubset(of: Set(points)))
            for i in inner.prefix(32) {
                guard let item = layout.nodes[i].item else { continue }
                let hit = layout.hit(layout.nodes[i].center, scale: scale, selected: [])
                try #require(hit?.item.ref == item.ref)
                #expect(hit?.disclosure == false)
            }
            let missing = Set(layout.nodes.indices).subtracting(points)
            if let j = missing.first, let item = layout.nodes[j].item {
                let center = layout.nodes[j].center
                #expect(layout.hit(center, scale: scale, selected: [])?.item.id != item.id)
                #expect(layout.hit(center, scale: scale, selected: [item.id])?.item.id == item.id)
            }
        }
    }

    @Test func aLocalFoldPreservesTheParentOnScreenAndGlobalFitStaysGlobal() throws {
        let folder = item("folder")
        let data = [folder] + (0..<120).map { _ in item(parent: folder.id) } + [item(), item(), item()]
        let world = try WorldTree(data)
        let open = try world.layout(), closed = try world.layout(collapsed: [folder.id])
        let size = CGSize(width: 756, height: 483)
        let original = try #require(open.node(folder.id)), small = try #require(closed.node(folder.id))
        var camera = TreeViewport()
        camera.retain(folder.id, in: size, from: closed, to: open)
        #expect(camera == TreeViewport())
        camera.reveal(original, in: size, on: open)
        camera.pan(by: CGSize(width: 132.75, height: -68.375), in: size, on: open)
        let first = camera.screen(original.center, in: size, on: open)
        let initialScale = camera.scale(in: size, for: open)
        for _ in 0..<100 {
            camera.retain(folder.id, in: size, from: open, to: closed)
            let p = camera.screen(small.center, in: size, on: closed)
            try #require(hypot(p.x - first.x, p.y - first.y) < 1e-8)
            try #require(abs(camera.scale(in: size, for: closed) - initialScale) < 1e-10)
            camera.retain(folder.id, in: size, from: closed, to: open)
        }
        let last = camera.screen(original.center, in: size, on: open)
        #expect(hypot(last.x - first.x, last.y - first.y) < 1e-8)
    }

    @Test func theTopPixelOfAMediumTreeUsesTheGlobalRepresentative() throws {
        var data: [AtlasItem] = []
        for _ in 0..<600 { data.append(item("folder", parent: data.last?.id)) }
        let layout = try WorldTree(data).layout()
        let size = CGSize(width: 940, height: 590)
        for (scale, y) in [(0.006, -5012.666666666664), (0.012, -17844.333333333336)] {
            var camera = TreeViewport()
            camera.center = CGPoint(x: 0, y: y)
            camera.exponent = log2(scale / camera.fitScale(in: size, for: layout))
            let visible = layout.visible(in: camera.rect(in: size, on: layout), scale: scale)
            let global = layout.visible(in: layout.bounds, scale: scale)
            #expect(Set(visible).isSubset(of: Set(global)))
            for index in visible where index != 0 {
                let node = layout.nodes[index]
                let hit = layout.hit(node.center, scale: scale, selected: [])
                try #require(hit?.item.ref == node.item?.ref)
            }
        }
    }

    @Test func aVisibleSliceOfALargeDotIsBothDrawnAndHittable() throws {
        let file = item()
        let layout = try WorldTree([file]).layout()
        let node = try #require(layout.node(file.id))
        let index = try #require(layout.lookup[file.id])
        let size = CGSize(width: 940, height: 590)
        let scale = 0.031
        var camera = TreeViewport()
        camera.exponent = log2(scale / camera.fitScale(in: size, for: layout))
        camera.center = CGPoint(x: node.center.x + 474 / scale, y: node.center.y)
        #expect(layout.visible(in: camera.rect(in: size, on: layout), scale: scale).contains(index))
        let hit = camera.document(CGPoint(x: 1, y: 295), in: size, on: layout)
        #expect(layout.hit(hit, scale: scale, selected: [file.id])?.item.ref == file.ref)
        #expect(layout.hit(hit, scale: scale, selected: []) == nil)
    }

    @Test func aSampledColumnStillConnectsItsTrueFirstAndLastLeaves() throws {
        let folder = item("folder")
        let records = [folder] + (0..<20_000).map { _ in item("file", parent: folder.id) }
        let layout = try WorldTree(records).layout()
        var limits = [WorldTree.Column: ClosedRange<CGFloat>]()
        for node in layout.nodes {
            guard let x = node.spineX, let parent = node.parent else { continue }
            let column = WorldTree.Column(parent: parent, x: x)
            let y = node.center.y + WorldTree.Node.forkRise
            let old = limits[column] ?? y...y
            limits[column] = min(old.lowerBound, y)...max(old.upperBound, y)
        }
        #expect(layout.stems.count == limits.count)
        for (column, range) in limits {
            let stem = try #require(layout.stems[column])
            #expect(stem.baseY == range.upperBound && stem.tipY == range.lowerBound)
            #expect(layout.nodes[column.parent].item?.ref == folder.ref)
        }
        let size = CGSize(width: 940, height: 590)
        var camera = TreeViewport()
        camera.exponent = -1
        let scale = camera.scale(in: size, for: layout)
        let visible = layout.visible(in: camera.rect(in: size, on: layout), scale: scale)
        #expect(visible.count < records.count / 2)
        let subset = Set(visible)
        let skipped = try #require(layout.nodes.indices.last { !subset.contains($0) && $0 > 1 })
        let leaf = layout.nodes[skipped]
        let ref = try #require(leaf.item?.ref)
        camera.reveal(leaf, in: size, on: layout)
        let detail = camera.scale(in: size, for: layout)
        let drawn = layout.visible(in: camera.rect(in: size, on: layout), scale: detail)
        #expect(drawn.contains(skipped))
        #expect(layout.hit(leaf.center, scale: detail, selected: [])?.item.ref == ref)
    }
}
