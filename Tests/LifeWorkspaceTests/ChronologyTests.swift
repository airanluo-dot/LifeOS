import Foundation
import LifeCore
import Testing
@testable import LifeWorkspace

@Suite("Super timeline · chronology, geometry and lossless navigation")
struct ChronologyTests {
    private let library = UUID()
    private let room = CGSize(width: 940, height: 590)

    private func entry(_ i: Int, time: Int64?, recorded: Int64 = 123) -> AtlasItem {
        let bits = UInt64(i)
        let id = UUID(uuid: (0, 1, 2, 3, 4, 5, 0x40, 0, 0x80, 0, 0, 0,
                             UInt8(truncatingIfNeeded: bits >> 24), UInt8(truncatingIfNeeded: bits >> 16),
                             UInt8(truncatingIfNeeded: bits >> 8), UInt8(truncatingIfNeeded: bits)))
        return AtlasItem(ref: Reference(library: library, object: id, revision: id),
                         title: "计划 / Study notes", kind: "note", occurredMS: time, recordedMS: recorded)
    }

    private func checkFrame(_ frame: ChronologyFrame, file: SourceLocation = #_sourceLocation) {
        #expect(frame.nodes.count + frame.hiddenAbove + frame.hiddenBelow + frame.hiddenLeft + frame.hiddenRight == frame.totalCount,
                sourceLocation: file)
        #expect((frame.nodes.count * 2...frame.nodes.count * 3).contains(frame.branches.count), sourceLocation: file)
        #expect(frame.branches.filter { $0.depth == 1 }.count == frame.nodes.count, sourceLocation: file)
        for (i, n) in frame.nodes.enumerated() {
            if !n.anchor.y.isFinite || n.anchor.x != frame.axisX || frame.y(for: n.timestamp) != n.anchor.y ||
                n.side != (n.rect.midX < frame.axisX ? -1 : 1) {
                Issue.record("Unstable time projection \(n.index)", sourceLocation: file)
                return
            }
            for other in frame.nodes.dropFirst(i + 1) where n.rect.intersects(other.rect) {
                Issue.record("Collision between \(n.index) and \(other.index)", sourceLocation: file)
                return
            }
        }
    }

    @Test func orderingTimeSourceAndDirection() throws {
        let rows = [entry(3, time: 102, recorded: 90), entry(4, time: nil, recorded: 103),
                    entry(1, time: 102, recorded: 90), entry(2, time: 99, recorded: 96)]
        let axis = Chronology(items: rows)
        var viewport = ChronologyViewport()
        let ascending = axis.layout(in: room, viewport: viewport)
        #expect(ascending.nodes.map(\.id) == [rows[3].id, rows[2].id, rows[0].id, rows[1].id])
        #expect(ascending.nodes.filter(\.usesRecordedFallback).map(\.id) == [rows[1].id])
        #expect(ascending.nodes[1].anchor.y == ascending.nodes[2].anchor.y)
        viewport.reverse(in: room, on: axis)
        let descending = axis.layout(in: room, viewport: viewport)
        #expect(descending.nodes.map(\.id) == ascending.nodes.reversed().map(\.id))
        for (a, b) in zip(ascending.nodes, descending.nodes.reversed()) {
            #expect(abs(a.anchor.y + b.anchor.y - room.height) < 0.00001)
            #expect(abs(a.rect.midY + b.rect.midY - room.height) < 0.00001)
        }
        viewport.reverse(in: room, on: axis)
        #expect(ascending.nodes == axis.layout(in: room, viewport: viewport).nodes)
        let recorded = Chronology(items: rows, recorded: true).layout(in: room, viewport: viewport)
        #expect(recorded.nodes.map(\.timestamp) == [90, 90, 96, 103])
        #expect(recorded.nodes.allSatisfy { !$0.usesRecordedFallback })
        #expect(axis.item(id: rows[2].id) == rows[2])
    }

    @Test func everyCardSurvivesExtremeSimultaneityAndIsReachable() throws {
        let rows = (0..<12_000).map { entry($0, time: 50) }
        let axis = Chronology(items: rows)
        var viewport = ChronologyViewport()
        let compact = axis.layout(in: room, viewport: viewport)
        checkFrame(compact)
        #expect(compact.nodes.count < 18)
        #expect(compact.visibleCandidates == rows.count)
        #expect(compact.hiddenLeft > 5900 && compact.hiddenRight > 5900)
        #expect(compact.nodes.allSatisfy { $0.anchor.y == compact.y(for: 50) })
        #expect(compact.nodes.contains { $0.rect.midY < $0.anchor.y })
        #expect(compact.nodes.contains { $0.rect.midY > $0.anchor.y })
        for i in [0, 1, 5, 6, 459, 1024, 2047, 9_000, 11_998, 11_999] {
            viewport.center(on: rows[i].id, in: room, axis: axis)
            let f = axis.layout(in: room, viewport: viewport)
            checkFrame(f)
            let node = try #require(f.nodes.first { $0.id == rows[i].id })
            #expect(CGRect(origin: .zero, size: room).contains(node.rect))
            #expect(f.node(at: CGPoint(x: node.rect.midX, y: node.rect.midY))?.item.ref == rows[i].ref)
            viewport.reverse(in: room, on: axis)
        }
        let restored = try JSONDecoder().decode(ChronologyViewport.self, from: JSONEncoder().encode(viewport))
        #expect(axis.layout(in: room, viewport: restored).nodes == axis.layout(in: room, viewport: viewport).nodes)
        viewport.fit()
        #expect(axis.layout(in: room, viewport: viewport).nodes == compact.nodes)
    }

    @Test func sparseEventsStayOnTheirActualTime() {
        let axis = Chronology(items: (0..<8).map { entry($0, time: Int64($0 * 1_000)) })
        let f = axis.layout(in: room, viewport: ChronologyViewport())
        checkFrame(f)
        #expect(f.nodes.count == 8 && !f.isTruncated)
        for node in f.nodes {
            #expect(abs(node.rect.midY - node.anchor.y) < 1e-8)
            #expect(node.lane == 0)
            #expect(f.time(atY: node.anchor.y) == node.timestamp)
        }
    }

    @Test func foldsContinuouslyAndReleasesWhenStretched() throws {
        let rows = (0..<72).map { entry($0, time: Int64($0 * 1000)) }
        let axis = Chronology(items: rows)
        var viewport = ChronologyViewport()
        let compact = try #require(axis.node(for: rows[12].id, in: room, viewport: viewport))
        #expect(compact.lane >= 2)
        var previousX = compact.rect.midX
        var intermediate = Set<Int>()
        for i in 1...600 {
            viewport.zoom = Double(i) / 100
            let node = try #require(axis.node(for: rows[12].id, in: room, viewport: viewport))
            #expect(abs(previousX - node.rect.midX) < 27)
            previousX = node.rect.midX
            intermediate.insert(Int(node.rect.midX))
        }
        let last = try #require(axis.node(for: rows[12].id, in: room, viewport: viewport))
        #expect(last.lane == 0 && abs(last.rect.midY - last.anchor.y) < 1e-8)
        #expect(intermediate.count > 40)
    }

    @Test func focalTimeSurvivesPinchAndPanAtLargeMagnification() throws {
        let times: [Int64] = [.min, -9, 1, 2, .max - 2, .max - 1, .max]
        let axis = Chronology(items: times.enumerated().map { entry($0, time: $1) })
        var viewport = ChronologyViewport()
        viewport.zoom = 60
        viewport.seek(to: Int64.max - 1)
        let before = axis.layout(in: room, viewport: viewport)
        let y = before.y(for: Int64.max - 2)
        let anchor = CGPoint(x: 460, y: y)
        viewport.magnify(by: 1.081, at: anchor, in: room, on: axis)
        let after = axis.layout(in: room, viewport: viewport)
        #expect(abs(after.y(for: Int64.max - 2) - y) < 1e-7)
        #expect(after.time(atY: y) == Int64.max - 2)
        viewport.pan(by: CGSize(width: 13.5, height: 7.25), in: room, on: axis)
        let translated = axis.layout(in: room, viewport: viewport)
        #expect(abs(translated.y(for: Int64.max - 2) - y - 7.25) < 1e-7)
        #expect(translated.axisX - after.axisX == 13.5)
        for i in times.indices {
            viewport.center(on: axis.items[i].id, in: room, axis: axis)
            let f = axis.layout(in: room, viewport: viewport)
            #expect(f.nodes.contains { $0.item.ref == axis.items[i].ref })
            #expect(f.time(atY: f.y(for: times[i])) == times[i])
            viewport.reverse(in: room, on: axis)
        }
    }

    @Test func compactEmptyNarrowAndInvalidGestureInputsAreSafe() throws {
        for n in 0...7 {
            let rows = (0..<n).map { entry($0, time: 99) }
            let axis = Chronology(items: rows)
            var viewport = ChronologyViewport()
            let narrow = CGSize(width: 155, height: 60)
            viewport.magnify(by: .infinity, at: .zero, in: narrow, on: axis)
            viewport.pan(by: CGSize(width: -Double.infinity, height: .zero), in: narrow, on: axis)
            let tiny = axis.layout(in: .zero, viewport: viewport)
            checkFrame(tiny)
            #expect(viewport == ChronologyViewport())
            for row in rows {
                viewport.center(on: row.id, in: narrow, axis: axis)
                let current = axis.layout(in: narrow, viewport: viewport)
                #expect(current.nodes.contains { $0.id == row.id })
                checkFrame(current)
            }
        }
    }

    @Test func randomizedProjectionMatchesIndependentCardQueries() {
        var state: UInt64 = 531
        func random(_ limit: Int) -> Int {
            state = (state &* 6_364_136_223_846_793_005) &+ 1_442_695_040_888_963_407
            return Int((state >> 16) % UInt64(limit))
        }
        for _ in 0..<16 {
            var time: Int64 = -10_000
            let items = (0..<(50 + random(212))).map { i in
                time += Int64([0, 1, 2, 5, 13, 41, 153, 360, 985][random(9)])
                return entry(i, time: time)
            }
            let axis = Chronology(items: items)
            var viewport = ChronologyViewport()
            for step in 0..<26 {
                let size = CGSize(width: 400 + random(920), height: 220 + random(500))
                let bounds = CGRect(origin: .zero, size: size)
                viewport.zoom = Double(random(720)) / 100
                viewport.reversed = random(2) == 0
                viewport.center(on: axis.items[random(axis.items.count)].id, in: size, axis: axis)
                viewport.pan(by: CGSize(width: random(1000) - 500, height: random(64) - 32), in: size, on: axis)
                if step == 0 { viewport.fit() }
                let f = axis.layout(in: size, viewport: viewport)
                checkFrame(f)
                var expected = Set<UUID>()
                for item in axis.items {
                    guard let node = axis.node(for: item.id, in: size, viewport: viewport) else {
                        Issue.record("Unknown current identity")
                        return
                    }
                    if step == 0 && (node.rect.minY < -0.0001 || node.rect.maxY > size.height + 0.0001) {
                        Issue.record("Fit lost a vertical leaf: \(node.rect)")
                        return
                    }
                    if node.rect.intersection(bounds).width > 0 && node.rect.intersection(bounds).height > 0 {
                        expected.insert(node.id)
                    }
                }
                #expect(Set(f.nodes.map(\.id)) == expected)
            }
        }
    }

    @Test func noTeleportAtFitBoundaryAndMidZoomTracksHorizontalLeaf() throws {
        let rows = (0..<24).map { entry($0, time: Int64(100 * $0)) }
        let axis = Chronology(items: rows)
        var v = ChronologyViewport()
        v.center(on: rows[12].id, in: room, axis: axis)
        v.pan(by: CGSize(width: 2, height: 95), in: room, on: axis)
        v.zoom = 0.0001
        let before = axis.layout(in: room, viewport: v)
        let middle = CGPoint(x: 470, y: 295)
        v.magnify(by: 0.995, at: middle, in: room, on: axis)
        let after = axis.layout(in: room, viewport: v)
        #expect(abs(after.y(for: 1200) - before.y(for: 1200)) < 0.1)
        v.fit()
        v.zoom = 0.90
        v.center(on: rows[12].id, in: room, axis: axis)
        let pinned = try #require(axis.node(for: rows[12].id, in: room, viewport: v))
        v.magnify(by: 1.125, at: CGPoint(x: pinned.rect.midX, y: pinned.rect.midY), in: room, on: axis)
        let held = try #require(axis.node(for: rows[12].id, in: room, viewport: v))
        #expect(abs(pinned.rect.midX - held.rect.midX) < 0.0001)
    }

    @Test func sliderTracksTheSameLeafFromWholeHistoryToIndividualMillisecond() throws {
        let rows = [entry(1, time: .min), entry(2, time: .max - 1), entry(3, time: .max)]
        let axis = Chronology(items: rows)
        var v = ChronologyViewport()
        let leaf = try #require(axis.node(for: rows[1].id, in: room, viewport: v))
        v.setZoom(91.25, at: leaf.anchor, in: room, on: axis, tracking: leaf.id)
        let expanded = try #require(axis.node(for: rows[1].id, in: room, viewport: v))
        #expect(abs(expanded.anchor.y - leaf.anchor.y) < 0.00001)
        #expect(axis.layout(in: room, viewport: v).time(atY: expanded.anchor.y) == Int64.max - 1)
    }

    @Test func coTemporalDistantBranchesUseOpenChannels() {
        let axis = Chronology(items: (0..<36).map { entry($0, time: 555) })
        let frame = axis.layout(in: CGSize(width: 4000, height: 540), viewport: .init())
        #expect(frame.nodes.count == 36)
        for node in frame.nodes where node.lane > 0 {
            let pieces = frame.branches.filter { $0.id == node.id }
            #expect(pieces.count == 3)
            #expect(pieces.first?.start == node.anchor)
            #expect(pieces.last?.end == node.attach)
            for link in zip(pieces, pieces.dropFirst()) { #expect(link.0.end == link.1.start) }
            for nearer in frame.nodes where nearer.side == node.side && nearer.lane < node.lane {
                let trunk = pieces[1]
                #expect(trunk.start.y == trunk.end.y)
                #expect(trunk.end.y < nearer.rect.minY || trunk.end.y > nearer.rect.maxY)
            }
        }
    }

    @Test func denseSeriesGeometryProfile() {
        let count = min(1_000_000, max(600, Int(ProcessInfo.processInfo.environment["LIFEOS_CHRONOLOGY_SCALE"] ?? "") ?? 2_048))
        // About a third simultaneous, another third regular, the rest a dense and irregular tail.
        let rows = (0..<count).map { i in
            let date: Int64
            if i < count / 3 { date = 0 }
            else if i < count * 2 / 3 { date = Int64(i * 100) }
            else { date = Int64(i * 100 + i % 13) }
            return entry(i, time: date)
        }
        let start = DispatchTime.now().uptimeNanoseconds
        let axis = Chronology(items: rows)
        let preparation = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        var timings: [Double] = [], seen = 0
        var view = ChronologyViewport()
        for i in 0...100 {
            let item = rows[(i * 7919) % count]
            let clock = DispatchTime.now().uptimeNanoseconds
            view.zoom = i.isMultiple(of: 3) ? 0 : max(0, log2(Double(count)) - 4 + Double(i % 11) / 10)
            view.center(on: item.id, in: room, axis: axis)
            let frame = axis.layout(in: room, viewport: view)
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - clock) / 1_000_000
            if i > 0 { timings.append(elapsed) }
            if frame.nodes.contains(where: { $0.id == item.id }) { seen += 1 }
            #expect(frame.nodes.count <= 72)
        }
        timings.sort()
        #expect(seen == 101)
        print("Chronology Swift geometry: N=\(count), setup-ms=\(preparation), projection-ms P50=\(timings[49]), P95=\(timings[94])")
    }
}
