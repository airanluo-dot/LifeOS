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
                guard checkRoutes(f) else { return }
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
        let card = ChronologyGeometry.card(in: room)
        for scenario in ["mixed", "nearThreshold", "coincident", "foldedMarks"] {
            let rows = (0..<count).map { i in
                let date: Int64
                switch scenario {
                case "nearThreshold": date = Int64(i * 1_000_000 + i % 13)
                case "coincident": date = 0
                case "foldedMarks": date = Int64(i)
                default:
                    if i < count / 3 { date = 0 }
                    else if i < count * 2 / 3 { date = Int64(i * 100) }
                    else { date = Int64(i * 100 + i % 13) }
                }
                return entry(i, time: date, recorded: Int64(i))
            }
            let start = DispatchTime.now().uptimeNanoseconds
            let axis = Chronology(items: rows)
            let preparation = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            var timings: [Double] = [], seen = 0, mostMarks = 0, mostFolds = 0
            var view = ChronologyViewport()
            let scales = view.geometry(in: room, axis: axis, card: card)
            let critical = log2(scales.pitch / 2_000_000 / scales.unit)
            for i in 0...100 {
                let item = rows[scenario == "nearThreshold" ? count - 1 - i : (i * 7919) % count]
                let clock = DispatchTime.now().uptimeNanoseconds
                switch scenario {
                case "nearThreshold": view.zoom = max(0, critical + 0.00015)
                case "mixed": view.zoom = i.isMultiple(of: 3) ? 0 : max(0, log2(Double(count)) - 4 + Double(i % 11) / 10)
                default: view.zoom = 0
                }
                view.center(on: item.id, in: room, axis: axis, card: card)
                let frame = axis.layout(in: room, viewport: view, card: card, foldEdges: true)
                let marks = frame.foldMarks(on: axis)
                let left = frame.step(onLeft: true, axis: axis)
                let right = frame.step(onLeft: false, axis: axis)
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - clock) / 1_000_000
                if i > 0 { timings.append(elapsed) }
                if frame.nodes.contains(where: { $0.id == item.id }) { seen += 1 }
                mostMarks = max(mostMarks, marks.count)
                mostFolds = max(mostFolds, frame.folds.count)
                #expect((left != nil) == (frame.hiddenLeft > 0))
                #expect((right != nil) == (frame.hiddenRight > 0))
                #expect(frame.nodes.count <= 72)
                #expect(marks.count <= 2 * (1 + Int(room.height / 6)))
                #expect(frame.visibleCandidates == frame.nodes.count + frame.hiddenLeft + frame.hiddenRight)
                if scenario == "coincident" {
                    #expect(frame.folds.count <= 6)
                    #expect(marks.count <= 2)
                }
            }
            timings.sort()
            #expect(seen == 101)
            print("Chronology Swift geometry: \(scenario), N=\(count), setup-ms=\(preparation), projection-ms P50=\(timings[49]), P95=\(timings[94]), marks=\(mostMarks), folds=\(mostFolds)")
        }
    }

    @Test func repeatedPinchPreservesDisplacedLeafAtTheActualHitPoint() throws {
        let data: [[Int64]] = [
            [0, 0, 0, 0, 0, 0, 10_000],
            [.min, .min, .min, .min, .min, .min, .max],
            (0..<24).map { Int64($0 * 1_000) }
        ]
        for times in data {
            let rows = times.enumerated().map { entry($0, time: $1, recorded: Int64($0)) }
            let axis = Chronology(items: rows)
            for reverse in [false, true] {
                var viewport = ChronologyViewport()
                viewport.reversed = reverse
                let frame = axis.layout(in: room, viewport: viewport)
                let leaf = try #require(frame.nodes.first { $0.index == 4 })
                let point = CGPoint(x: leaf.rect.midX + 13, y: leaf.rect.midY - 8)
                #expect(frame.node(at: point)?.id == leaf.id)
                for _ in 0..<50 {
                    viewport.magnify(by: 1.035, at: point, in: room, on: axis)
                    let next = try #require(axis.layout(in: room, viewport: viewport).node(at: point))
                    #expect(next.id == leaf.id)
                    #expect(abs(next.rect.midY - leaf.rect.midY) < 0.0001)
                    #expect(abs(next.rect.midX - leaf.rect.midX) < 0.0001)
                }
            }
        }
    }

    /// Every cubic lies in the convex hull of its four knots. Subdivide ambiguously
    /// overlapping hulls so this checks the whole curve, not just isolated sample points.
    private func avoids(_ box: CGRect, _ a: CGPoint, _ b: CGPoint, _ c: CGPoint,
                        _ d: CGPoint, depth: Int = 10) -> Bool {
        if min(a.x, b.x, c.x, d.x) > box.maxX || max(a.x, b.x, c.x, d.x) < box.minX ||
            min(a.y, b.y, c.y, d.y) > box.maxY || max(a.y, b.y, c.y, d.y) < box.minY { return true }
        if depth == 0 { return false }
        func half(_ p: CGPoint, _ q: CGPoint) -> CGPoint {
            CGPoint(x: (p.x + q.x) / 2, y: (p.y + q.y) / 2)
        }
        let ab = half(a, b), bc = half(b, c), cd = half(c, d)
        let abc = half(ab, bc), bcd = half(bc, cd)
        let center = half(abc, bcd)
        return avoids(box, a, ab, abc, center, depth: depth - 1)
            && avoids(box, center, bcd, cd, d, depth: depth - 1)
    }

    private func checkRoutes(_ frame: ChronologyFrame) -> Bool {
        for link in frame.branches {
            for other in frame.nodes where other.id != link.id && other.side == link.side {
                guard avoids(other.rect.insetBy(dx: -2, dy: -2), link.start, link.control1, link.control2, link.end)
                else {
                    let from = frame.nodes.first { $0.id == link.id }?.index ?? -1
                    Issue.record("Branch \(from) intersects card \(other.index) \(other.rect) via \(link)")
                    return false
                }
            }
        }
        return true
    }

    @Test func irregularAndEquidistantBundlesRouteAroundInnerCards() {
        let data: [[Int64]] = [
            (0..<24).map { Int64($0 * 1000) },
            [0, 0, 0, 0, 0, 0, 5, 6, 7, 8, 9, 10, 12, 13, 14, 15, 16, 17, 18, 19, 20, 100],
            (0..<24).map { _ in Int64(0) }
        ]
        for times in data {
            let axis = Chronology(items: times.enumerated().map { entry($0, time: $1, recorded: Int64($0)) })
            for reverse in [false, true] {
                var viewport = ChronologyViewport()
                viewport.reversed = reverse
                for size in [room, CGSize(width: 3600, height: 590)] {
                    for step in 0...60 {
                        viewport.zoom = Double(step) / 20
                        if !checkRoutes(axis.layout(in: size, viewport: viewport)) { return }
                    }
                }
            }
        }
    }

    @Test func blankAndAxisPinchesHoldTheSameTimeAcrossBothDirectionsAndExtremes() {
        let axis = Chronology(items: [entry(0, time: .min), entry(1, time: .max)])
        for reversed in [false, true] {
            for y in [145.0, 243, 347, 429.5] {
                for x in [20.0, 470.0] {
                    var view = ChronologyViewport()
                    view.reversed = reversed
                    let point = CGPoint(x: x, y: y)
                    let initial = axis.layout(in: room, viewport: view)
                    #expect(initial.node(at: point) == nil)
                    let stamp = initial.time(atY: point.y)
                    for _ in 0..<1200 {
                        view.magnify(by: 1.035, at: point, in: room, on: axis)
                    }
                    let enlarged = axis.layout(in: room, viewport: view)
                    #expect(enlarged.time(atY: point.y) == stamp)
                    for _ in 0..<1200 {
                        view.magnify(by: 1 / 1.035, at: point, in: room, on: axis)
                    }
                    let returned = axis.layout(in: room, viewport: view)
                    #expect(returned.time(atY: point.y) == stamp)
                    #expect(abs(returned.y(for: .min) - initial.y(for: .min)) < 0.00001)
                }
            }
        }
    }

    private func sampleTimeline() -> Chronology {
        // A busy morning, then sparse dates and three records added months later.
        let days: [Int64] = [0, 0, 0, 0, 0, 0, 1, 3, 7, 14, 25, 52, 87, 125, 178, 178, 178]
        return Chronology(items: days.enumerated().map { i, d in
            entry(i, time: d * 86_400_000 + (i == 5 ? 3_600_000 : 0), recorded: Int64(i))
        })
    }

    @Test func shortWindowHasCompleteLabelsAndTheSparseTailReturnsToTheSpine() {
        let axis = sampleTimeline()
        let size = CGSize(width: 834, height: 481)
        let card = ChronologyGeometry.card(in: size)
        var viewport = ChronologyViewport()
        for reverse in [false, true] {
            viewport.reversed = reverse
            let frame = axis.layout(in: size, viewport: viewport, card: card, foldEdges: true)
            checkFrame(frame)
            #expect(checkRoutes(frame))
            #expect(frame.nodes.count == axis.items.count)
            #expect(frame.folds.isEmpty)
            let safe = CGRect(origin: .zero, size: size).insetBy(dx: 8, dy: 8)
            #expect(frame.nodes.allSatisfy { safe.contains($0.rect) && frame.opacity(of: $0) == 1 })
            #expect(frame.nodes.contains { $0.lane > 0 })
        }
    }

    @Test func isolatedDatesReturnEvenWhenTheHeadOfTheirBundleIsFolded() throws {
        let axis = sampleTimeline()
        let size = CGSize(width: 640, height: 481)
        let card = ChronologyGeometry.card(in: size)
        var view = ChronologyViewport()
        let pin = try #require(axis.node(for: axis.items[0].id, in: size, viewport: view, card: card))
        for _ in 0..<4 {
            view.magnify(by: sqrt(2), at: pin.anchor, in: size, on: axis, card: card, tracking: pin.id)
        }
        for reversed in [false, true] {
            view.reversed = reversed
            let frame = axis.layout(in: size, viewport: view, card: card, foldEdges: true)
            checkFrame(frame)
            #expect(checkRoutes(frame))
            let hidden = Set(frame.folds.flatMap { fold in (0..<fold.count).map { fold.index($0) } })
            #expect(hidden.contains(6) && hidden.contains(7))
            for index in [10, 11] {
                let leaf = try #require(frame.nodes.first { $0.index == index })
                #expect(leaf.lane == 0)
                #expect(abs(leaf.rect.midY - leaf.anchor.y) < 0.00001)
                #expect(frame.opacity(of: leaf) == 1)
                #expect(!hidden.contains(index))
                #expect(leaf == axis.node(for: leaf.id, in: size, viewport: view, card: card))
                #expect(leaf.rect.intersects(CGRect(origin: .zero, size: size)))
            }
        }
    }

    @Test func aDistantIsolatedDateMovesThroughVisibleColumnsWithoutJumping() throws {
        // The penultimate pair would otherwise remain two thousand lanes away.
        let axis = Chronology(items: (0..<12_005).map { i in
            entry(i, time: i < 12_002 ? 0 : i < 12_004 ? 1_000 : 10_000, recorded: Int64(i))
        })
        let size = CGSize(width: 640, height: 481)
        let card = ChronologyGeometry.card(in: size)
        let id = axis.items[12_002].id
        var view = ChronologyViewport()
        view.seek(to: 1_000)
        let fit = view.geometry(in: size, axis: axis, card: card)
        func zoom(at step: Int) -> Double {
            // A simultaneous bundle's last row is one pitch below the common anchor.
            let scale = 2 + 0.4 * Double(step) / 128
            return log2(scale * fit.pitch / (1_000 * fit.unit))
        }

        var positions = [CGFloat]()
        for step in 0...128 {
            view.zoom = zoom(at: step)
            let node = try #require(axis.node(for: id, in: size, viewport: view, card: card))
            let frame = axis.layout(in: size, viewport: view, card: card, foldEdges: true)
            checkFrame(frame)
            #expect(checkRoutes(frame))
            #expect(frame.folds.count <= 12)
            #expect(frame.nodes.contains(where: { $0.id == id }) == (frame.opacity(of: node) > 0))
            if let previous = positions.last {
                #expect(node.rect.midX + 0.00001 >= previous)
                if node.rect.midX >= 0 { #expect(node.rect.midX - previous < 16) }
            }
            positions.append(node.rect.midX)
        }
        #expect(positions[0] < -300_000)
        #expect(positions[128] > 180)
        #expect(positions.filter { $0 > 0 }.count > 40)
        for step in (0...128).reversed() {
            view.zoom = zoom(at: step)
            let node = try #require(axis.node(for: id, in: size, viewport: view, card: card))
            #expect(node.rect.midX == positions[step])
        }

        view.center(on: id, in: size, axis: axis, card: card)
        let pin = try #require(axis.node(for: id, in: size, viewport: view, card: card))
        let point = CGPoint(x: pin.rect.midX + 15, y: pin.rect.midY - 4)
        for step in 1...128 {
            view.setZoom(zoom(at: step), at: point, in: size, on: axis, card: card)
            let frame = axis.layout(in: size, viewport: view, card: card, foldEdges: true)
            let moved = try #require(frame.node(at: point))
            #expect(moved.id == id)
            #expect(abs(moved.rect.midX - pin.rect.midX) < 0.00001)
            #expect(abs(moved.rect.midY - pin.rect.midY) < 0.00001)
        }
    }

    @Test func foldedRangesCountEveryLeafAndPanInBothDirections() throws {
        let sequence = (0..<12_000).map { entry($0, time: 0, recorded: Int64($0)) }
        let axis = Chronology(items: sequence)
        for width in [415.0, 660, 834, 1_900] {
            let size = CGSize(width: width, height: 481)
            let card = ChronologyGeometry.card(in: size)
            for onLeft in [true, false] {
                var view = ChronologyViewport()
                var seen = Set<Int>()
                for _ in 0..<6 {
                    let frame = axis.layout(in: size, viewport: view, card: card, foldEdges: true)
                    checkFrame(frame)
                    #expect(checkRoutes(frame))
                    #expect(frame.folds.count <= 4)
                    #expect(frame.foldMarks(on: axis).count <= 2)
                    #expect(frame.nodes.allSatisfy { frame.opacity(of: $0) > 0 })
                    var membership = Set(frame.nodes.map(\.index))
                    for folded in frame.folds {
                        for k in 0..<folded.count { membership.insert(folded.index(k)) }
                    }
                    #expect(membership.count == sequence.count)
                    let before = seen.count
                    seen.formUnion(frame.nodes.map(\.index))
                    #expect(seen.count > before)
                    let delta = try #require(frame.step(onLeft: onLeft, axis: axis))
                    view.pan(by: delta, in: size, on: axis, card: card)
                }

                view.pan(by: CGSize(width: onLeft ? -1e9 : 1e9, height: 0), in: size, on: axis, card: card)
                let beyond = axis.layout(in: size, viewport: view, card: card, foldEdges: true)
                let step = try #require(beyond.step(onLeft: onLeft, axis: axis))
                view.pan(by: step, in: size, on: axis, card: card)
                let returned = axis.layout(in: size, viewport: view, card: card, foldEdges: true)
                #expect(!returned.nodes.isEmpty)
            }
        }
    }

    @Test func foldedMarksStayAtTheirRealTimes() throws {
        let axis = Chronology(items: (0..<120).map { entry($0, time: Int64($0 / 24) * 200) })
        let size = CGSize(width: 600, height: 668)
        let card = ChronologyGeometry.card(in: size)
        for reverse in [false, true] {
            var view = ChronologyViewport()
            view.reversed = reverse
            let frame = axis.layout(in: size, viewport: view, card: card, foldEdges: true)
            let marks = frame.foldMarks(on: axis)
            for i in 0..<5 {
                let y = frame.y(for: Int64(i) * 200)
                for side in [-1, 1] {
                    #expect(marks.contains { $0.side == side && $0.y == y })
                }
            }
        }
    }

    @Test func edgeNavigationNeverOmitsTheNearestFoldingColumn() {
        // A later group can turn back towards the spine inside a compressed off-screen run.
        // Searching only the endpoints of the whole run used to jump past indices 43,45,47.
        var state: UInt64 = 42
        var t: Int64 = 0
        let intervals = [0, 0, 0, 1, 1, 33, 78, 200, 400, 2_000]
        let irregular: [Int64] = (0..<96).map { _ in
            state = state &* 1_234_567_8765 &+ 12_345
            t += Int64(intervals[Int((state >> 16) % 10)])
            return t
        }
        let samples: [([Int64], CGSize, Double)] = [
            (irregular, CGSize(width: 410, height: 760), 1.3),
            (irregular, CGSize(width: 320, height: 250), 1.8),
            ((0..<96).map { Int64($0 * 1_000) }, CGSize(width: 320, height: 360), 1.8),
            // At this scale a single bundle can fold on opposite edges of the window.
            ((0..<96).map { Int64($0 * 1_000) }, CGSize(width: 250, height: 760), 2.7),
            (Array(repeating: 10, count: 96), CGSize(width: 250, height: 420), 0)
        ]
        for (stamps, size, zoom) in samples {
            let axis = Chronology(items: stamps.enumerated().map { entry($0, time: $1, recorded: Int64($0)) })
            let card = ChronologyGeometry.card(in: size)
            for reverse in [false, true] {
                var original = ChronologyViewport()
                original.reversed = reverse
                original.zoom = zoom
                let expected = Set(axis.items.compactMap { item -> UUID? in
                    guard let node = axis.node(for: item.id, in: size, viewport: original, card: card),
                          node.rect.maxY > 0, node.rect.minY < size.height else { return nil }
                    return item.id
                })
                var visited = Set<UUID>()
                for left in [true, false] {
                    var view = original
                    var previous = Set<UUID>()
                    for page in 0...stamps.count {
                        let frame = axis.layout(in: size, viewport: view, card: card, foldEdges: true)
                        let visible = Set(frame.nodes.map(\.id))
                        if page > 0, visible.isSubset(of: previous) {
                            Issue.record("Step did not reveal another event")
                            return
                        }
                        previous.formUnion(visible)
                        let marks = frame.foldMarks(on: axis)
                        var all = visible
                        for fold in frame.folds {
                            for k in 0..<fold.count {
                                let idx = fold.index(k)
                                let item = axis.items[idx]
                                if !all.insert(item.id).inserted {
                                    Issue.record("Repeated folded index")
                                    return
                                }
                                let y = frame.y(for: axis.times[idx])
                                if (0...size.height).contains(y) && !marks.contains(where: {
                                    $0.side == (fold.parity == 0 ? -1 : 1) && abs($0.y - y) < 6
                                }) {
                                    Issue.record("A viewport edge suppressed a visible time")
                                    return
                                }
                            }
                        }
                        #expect(all == expected)
                        #expect(frame.visibleCandidates == expected.count)
                        #expect(frame.hiddenLeft + frame.hiddenRight == expected.count - visible.count)
                        visited.formUnion(visible)
                        guard let movement = frame.step(onLeft: left, axis: axis) else { break }
                        view.pan(by: movement, in: size, on: axis, card: card)
                    }
                }
                #expect(visited == expected)
            }
        }
    }

    @Test func directRevealKeepsTheChosenLeafInArbitraryColumns() throws {
        let sequence = (0..<2_047).map { entry($0, time: Int64($0 / 801), recorded: Int64($0)) }
        let axis = Chronology(items: sequence)
        for width in [320, 425, 760, 1024, 1420] {
            let size = CGSize(width: width, height: 483)
            let card = ChronologyGeometry.card(in: size)
            let room = CGRect(origin: .zero, size: size)
            var viewport = ChronologyViewport()
            for i in [0, 3, 5, 100, 309, 701, 1502, 2046] {
                viewport.reversed.toggle()
                viewport.zoom = Double(i % 16) / 4
                viewport.center(on: sequence[i].id, in: size, axis: axis, card: card)
                let frame = axis.layout(in: size, viewport: viewport, card: card, foldEdges: true)
                let pinned = try #require(frame.nodes.first { $0.id == sequence[i].id })
                #expect(frame.opacity(of: pinned) == 1)
                #expect(room.contains(pinned.rect))
                let point = CGPoint(x: pinned.rect.midX, y: pinned.rect.midY)
                viewport.magnify(by: 1.0025, at: point, in: size, on: axis, card: card)
                let after = axis.layout(in: size, viewport: viewport, card: card, foldEdges: true)
                let moved = try #require(after.node(at: point))
                #expect(moved.id == pinned.id)
                #expect(abs(moved.rect.midX - point.x) < 0.0001)
                #expect(abs(moved.rect.midY - point.y) < 0.0001)
            }
        }
    }
}
