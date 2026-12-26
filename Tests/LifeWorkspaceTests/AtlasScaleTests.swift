import Foundation
import LifeCore
import Testing
@testable import LifeWorkspace

/// Small by default. The same test drives the reproducible, opt-in size sweeps in
/// Reports/SpatialAcceptance.md. No user database or graphics device participates.
@Suite("Atlas catalog and tree viewport measurements")
struct AtlasScaleTests {
    @Test func catalogAndTreeViewport() throws {
        let env = ProcessInfo.processInfo.environment
        let count = max(100, min(1_000_000, Int(env["LIFEOS_ATLAS_SIZE"] ?? "") ?? 512))
        let files = env["LIFEOS_ATLAS_INPUT"] == "files"
        let library = UUID(), folder = UUID()
        var rows: [AtlasItem] = []
        rows.reserveCapacity(count)
        for i in 0..<count {
            let id = i == 0 ? folder : UUID()
            let day: Int64? = files ? nil : Int64(i * 7919 % count) * 3_600_000
            rows.append(AtlasItem(ref: Reference(library: library, object: id, revision: id),
                                   title: "Entry \(i)", kind: i == 0 ? "folder" : "file",
                                   parent: i == 0 ? nil : folder, occurredMS: day, recordedMS: Int64(i)))
        }
        func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
        func elapsed(_ start: UInt64) -> Double { Double(now() - start) / 1e6 }
        let start = now()
        let catalog = try AtlasCatalog(items: rows)
        let setup = elapsed(start)
        let layoutStart = now()
        let layout = try catalog.world.layout()
        let arranged = elapsed(layoutStart)
        try #require(layout.nodes.count == count + 1)
        var settings = AtlasState()
        for folders in [true, false] {
            settings.showFoldersInTime = folders
            for recorded in [false, true] {
                settings.recorded = recorded
                let axis = catalog.axis(for: settings)
                #expect(axis.items.count == (folders ? count : count - 1))
                #expect(axis.recorded == recorded)
                #expect((axis.position[folder] != nil) == folders)
            }
        }
        let size = CGSize(width: 940, height: 590)
        print("Atlas rows=\(count) undated=\(files) catalog-ms=\(setup) tree-ms=\(arranged)")
        for overview in [true, false] {
            var times = [Double](), kept = 0, connected = 0
            for i in 0...100 {
                var camera = TreeViewport()
                let index = 1 + i * 7919 % count
                if !overview { camera.reveal(layout.nodes[index], in: size, on: layout) }
                let clock = now()
                let scale = camera.scale(in: size, for: layout)
                let extent = camera.rect(in: size, on: layout)
                let visible = layout.visible(in: extent, scale: scale)
                let links = scale < WorldTree.Layout.overviewScale ? layout.overviewEdges(in: extent, visible: visible, active: [])
                                         : layout.edges(through: extent)
                let time = elapsed(clock)
                if i > 0 { times.append(time) }
                kept += visible.count
                connected += links.count
                if !overview { #expect(visible.contains(index)) }
            }
            times.sort()
            print("World tree overview=\(overview) leaves=\(kept / 101) links=\(connected / 101) P50-ms=\(times[49]) P95-ms=\(times[94])")
        }
    }
}
