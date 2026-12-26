import Foundation
import XCTest

/// Runs in a disposable account. The test navigates the native UI and never reads the store.
/// Screenshots and accessibility diagnostics are collected only after creating a fresh example.
final class SpatialUITests: XCTestCase {
    private enum Failure: Error {
        case noWindow
        case cannotStartExample
        case unavailable(String)
        case unexpectedState(String)
    }

    @MainActor
    func testSpatialViews() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
                               "-LifeOSAppearance", "light"]
        app.launch()
        app.activate()
        guard app.windows.firstMatch.waitForExistence(timeout: 25) else { throw Failure.noWindow }
        try newExample(in: app)

        do {
            try exerciseTree(in: app)
            try exerciseTimeline(in: app)
            try createAndFindFolder(in: app)
            try dragFileIntoNewBranch(in: app)
            try createInFocusedBranch(in: app)
        } catch {
            diagnose(app, step: String(describing: error))
            throw error
        }
    }


    @MainActor
    func testCompactSpatialViews() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
                               "-LifeOSAppearance", "dark"]
        app.launch()
        app.activate()
        let window = app.windows.firstMatch
        guard window.waitForExistence(timeout: 25) else { throw Failure.noWindow }
        try newExample(in: app)
        do {
            let startingWidth = window.frame.width
            if startingWidth > 836 {
                let edge = window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5))
                    .withOffset(CGVector(dx: -1, dy: 0))
                edge.click(forDuration: 0.25, thenDragTo: edge.withOffset(CGVector(dx: 830 - startingWidth, dy: 0)))
            }
            app.typeKey("1", modifierFlags: [.option, .command])
            _ = try find("atlas.canvas", in: app)
            try measureCanvas(in: app, view: "Compact world tree")
            try click("atlas.branches", in: app)
            let expand = app.menuItems.matching(NSPredicate(
                format: "title IN %@", ["全部展开", "Expand All"] as NSArray
            )).firstMatch
            guard expand.waitForExistence(timeout: 6) else { throw Failure.unavailable("Expand all") }
            expand.click()
            try capture(app, as: "27-world-tree-expanded-dark")
            try jump("audio", in: app)
            try testZoomExtremes(app, title: "World tree")
            app.typeKey("2", modifierFlags: [.option, .command])
            _ = try find("atlas.reverse", in: app)
            try measureCanvas(in: app, view: "Compact super timeline")
            try click("atlas.fit", in: app)
            let right = try value("atlas.right", in: app)
            try capture(app, as: "28-super-timeline-folded-dark")
            try click("atlas.left", in: app)
            _ = try changed("atlas.right", from: right, in: app)
            try capture(app, as: "29-super-timeline-revealed-dark")
            try click("atlas.right", in: app)
            try click("atlas.fit", in: app)
            try jump("audio", in: app)
            try testZoomExtremes(app, title: "Super timeline")
            try createAtPointedTime(in: app)
            if startingWidth > window.frame.width {
                let edge = window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5))
                    .withOffset(CGVector(dx: -1, dy: 0))
                let target = edge.withOffset(CGVector(dx: startingWidth - window.frame.width, dy: 0))
                edge.click(forDuration: 0.25, thenDragTo: target)
            }
        } catch {
            diagnose(app, step: String(describing: error))
            throw error
        }
    }

    @MainActor
    private func testZoomExtremes(_ app: XCUIApplication, title: String) throws {
        let slider = try find("atlas.zoomSlider", in: app)
        let initial = try value("atlas.zoomValue", in: app)
        slider.adjust(toNormalizedSliderPosition: 0.78)
        let zoomed = try changed("atlas.zoomValue", from: initial, in: app)
        slider.adjust(toNormalizedSliderPosition: 0.98)
        let extreme = try changed("atlas.zoomValue", from: zoomed, in: app)
        guard slider.normalizedSliderPosition > 0.85, !app.windows.firstMatch.screenshot().pngRepresentation.isEmpty
        else { throw Failure.unexpectedState("Unavailable at extreme zoom") }
        app.typeKey("0", modifierFlags: .command)
        let returned = try changed("atlas.zoomValue", from: extreme, in: app)
        guard returned.contains("100%") else { throw Failure.unexpectedState("Fit shortcut at extreme zoom") }
        note([initial, zoomed, extreme, returned].joined(separator: " → "), as: title + " extreme zoom")
    }

    @MainActor
    private func newExample(in app: XCUIApplication) throws {
        let welcome = element("welcome.example", in: app)
        if welcome.waitForExistence(timeout: 3) {
            guard welcome.isEnabled else { throw Failure.cannotStartExample }
            welcome.click()
        } else {
            // An existing workspace belongs to its user. Start a new isolated library first.
            let file = app.menuBars.menuBarItems.matching(
                NSPredicate(format: "title IN %@", ["文件", "File"] as NSArray)
            ).firstMatch
            guard file.waitForExistence(timeout: 10) else { throw Failure.cannotStartExample }
            file.click()
            let command = app.menuItems.matching(NSPredicate(
                format: "identifier == %@ OR title IN %@", "library.example",
                ["体验独立示例", "Try a Separate Example"] as NSArray
            )).firstMatch
            guard command.waitForExistence(timeout: 5), command.isEnabled else {
                throw Failure.cannotStartExample
            }
            command.click()
        }
        note("Restored window count " + String(app.windows.count), as: "Example window isolation")
        guard element("reader.title.claim", in: app).waitForExistence(timeout: 15),
              element("selection.list", in: app).waitForNonExistence(timeout: 6),
              element("reference.open.waveform", in: app).waitForExistence(timeout: 10)
        else { throw Failure.cannotStartExample }
    }

    @MainActor
    private func exerciseTree(in app: XCUIApplication) throws {
        let window = app.windows.firstMatch
        // Restore the wider case explicitly. macOS can remember the compact test's
        // window frame between launches even after the previous app was closed.
        let width = window.frame.width
        let delta = 1022 - window.frame.maxX
        if width < 980 && delta > 24 {
            let edge = window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5))
                .withOffset(CGVector(dx: -1, dy: 0))
            edge.click(forDuration: 0.3, thenDragTo: edge.withOffset(CGVector(dx: delta, dy: 0)))
        }
        try click("sidebar.worldTree", in: app)
        try measureCanvas(in: app, view: "World tree")
        _ = try find("atlas.newFolder", in: app)
        _ = try find("atlas.zoomValue", in: app)
        try capture(app, as: "17-world-tree")

        try jump("folder", in: app)
        let expanded = try value("atlas.fold", in: app)
        try click("atlas.fold", in: app)
        let collapsed = try changed("atlas.fold", from: expanded, in: app)
        try capture(app, as: "18-world-tree-folded")
        try click("atlas.fold", in: app)
        let reopened = try changed("atlas.fold", from: collapsed, in: app)
        guard expanded == reopened else { throw Failure.unexpectedState("Reopened folder") }

        try click("atlas.focusBranch", in: app)
        _ = try find("atlas.root", in: app)
        let before = try value("atlas.zoomValue", in: app)
        try capture(app, as: "19a-world-tree-focused")
        try click("atlas.zoomIn", in: app)
        let enlarged = try changed("atlas.zoomValue", from: before, in: app)
        try capture(app, as: "19-world-tree-branch-detail")
        try click("atlas.zoomOut", in: app)
        _ = try changed("atlas.zoomValue", from: enlarged, in: app)
        try click("atlas.root", in: app)

        try jump("audio", in: app)
        try click("atlas.selected.collect", in: app)
        _ = try find("selection.entry.waveform", in: app)
        try capture(app, as: "20-world-tree-collected")
        // Reveal centers the leaf in the actual viewport at any window size.
        // Hit the drawing itself, independently of the footer action used for PDFs below.
        let zoom = try value("atlas.zoomValue", in: app)
        let drawing = try find("atlas.canvas", in: app)
        drawing.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).doubleClick()
        _ = try find("reader.title.audio", in: app)
        app.typeKey("[", modifierFlags: .command)
        _ = try find("atlas.canvas", in: app)
        guard try value("atlas.zoomValue", in: app) == zoom else {
            throw Failure.unexpectedState("World tree camera was reset on Back")
        }
        _ = try find("atlas.newFolder", in: app)
        _ = try find("selection.entry.waveform", in: app)
    }

    @MainActor
    private func exerciseTimeline(in app: XCUIApplication) throws {
        try click("sidebar.superTimeline", in: app)
        try measureCanvas(in: app, view: "Super timeline")
        _ = try find("atlas.timeBasis", in: app)
        _ = try find("selection.entry.waveform", in: app)
        if try find("atlas.fit", in: app).isEnabled { try click("atlas.fit", in: app) }
        let compressed = try value("atlas.zoomValue", in: app)
        try capture(app, as: "21-super-timeline-compressed")
        // Zoom from the fitted span using a real date as the initial anchor.
        try jump("audio", in: app)
        try click("atlas.fit", in: app)
        var scale = try value("atlas.zoomValue", in: app)
        var scales = [scale]
        for _ in 0..<4 {
            try click("atlas.zoomIn", in: app)
            scale = try changed("atlas.zoomValue", from: scale, in: app)
            scales.append(scale)
        }
        guard Set(scales).count == scales.count else { throw Failure.unexpectedState("Timeline zoom range") }
        note(scales.joined(separator: " → "), as: "Timeline magnifications")
        try capture(app, as: "22-super-timeline-stretched")

        let order = try value("atlas.reverse", in: app)
        try click("atlas.reverse", in: app)
        _ = try changed("atlas.reverse", from: order, in: app)
        try capture(app, as: "23-super-timeline-reversed")
        let fineScale = try continuousZoom(in: app)
        try click("atlas.fit", in: app)
        let fitted = try changed("atlas.zoomValue", from: fineScale, in: app)
        guard fitted == compressed else { throw Failure.unexpectedState("Timeline fit") }
        try click("atlas.list", in: app)
        guard element("atlas.canvas", in: app).waitForNonExistence(timeout: 8) else {
            throw Failure.unexpectedState("List still covered by canvas")
        }
        try capture(app, as: "24-super-timeline-accessible-list")
        try click("atlas.list", in: app)
        _ = try find("atlas.canvas", in: app)
        try jump("pdf", in: app)
        try click("atlas.selected.collect", in: app)
        _ = try find("selection.entry.waveform", in: app)
        _ = try find("selection.entry.doc.richtext", in: app)
        try capture(app, as: "25-super-timeline-collected")
        try click("atlas.selected.open", in: app)
        _ = try find("reader.title.pdf", in: app)
        app.typeKey("[", modifierFlags: .command)
        _ = try find("atlas.reverse", in: app)
        _ = try find("selection.entry.waveform", in: app)
        _ = try find("selection.entry.doc.richtext", in: app)
    }

    @MainActor
    private func createAndFindFolder(in app: XCUIApplication) throws {
        // This happens only in the new example and never changes any pre-existing library.
        // The name is ASCII so it can be typed independently of the host input method.
        let name = "Cedar"
        try click("sidebar.worldTree", in: app)
        try click("atlas.newFolder", in: app)
        let field = try find("folder.name", in: app)
        field.click()
        field.typeText(name)
        let save = try find("sheet.confirm", in: app)
        try click("sheet.confirm", in: app)
        guard save.waitForNonExistence(timeout: 10) else {
            throw Failure.unexpectedState("Folder sheet remained open")
        }

        try click("atlas.index", in: app)
        let filter = try find("atlas.filter", in: app)
        filter.click()
        filter.typeText(name)
        try click("atlas.jump.folder", in: app)
        guard filter.waitForNonExistence(timeout: 6) else {
            throw Failure.unexpectedState("Folder search did not dismiss")
        }
        try click("atlas.selected.open", in: app)
        let heading = try find("reader.title.folder", in: app)
        let title = [heading.title, heading.label, heading.value as? String ?? ""]
        guard title.contains(name) else { throw Failure.unexpectedState("Opened the wrong folder") }
        app.typeKey("[", modifierFlags: .command)
        _ = try find("atlas.canvas", in: app)
        _ = try find("atlas.newFolder", in: app)
        _ = try find("selection.entry.waveform", in: app)
        _ = try find("selection.entry.doc.richtext", in: app)
        try capture(app, as: "26-world-tree-new-folder")
    }


    @MainActor
    private func card(_ kind: String, title: String, in app: XCUIApplication) throws -> XCUIElement {
        let predicate = NSPredicate(format: "identifier BEGINSWITH %@ AND (label == %@ OR title == %@)",
                                    "atlas.card." + kind + ".", title, title)
        let result = app.windows.firstMatch.descendants(matching: .any).matching(predicate).firstMatch
        guard result.waitForExistence(timeout: 8), !result.frame.isEmpty else {
            throw Failure.unavailable("No accessible node for " + title)
        }
        return result
    }

    @MainActor
    private func dragFileIntoNewBranch(in app: XCUIApplication) throws {
        // The button bounds come from the real vector geometry. This uses a drag,
        // confirms the move, then verifies membership by focusing the new branch.
        try click("atlas.fit", in: app)
        let from = try card("audio", title: "课程讨论.m4a", in: app)
        let to = try card("folder", title: "Cedar", in: app)
        let center = CGVector(dx: 0.5, dy: 0.5)
        let originalIdentity = from.identifier
        from.coordinate(withNormalizedOffset: center)
            .click(forDuration: 0.35, thenDragTo: to.coordinate(withNormalizedOffset: center))
        let button = try find("sheet.confirm", in: app)
        try click("sheet.confirm", in: app)
        guard button.waitForNonExistence(timeout: 10) else { throw Failure.unexpectedState("Move not confirmed") }
        try click("atlas.fit", in: app)
        let branch = try card("folder", title: "Cedar", in: app)
        branch.coordinate(withNormalizedOffset: center).doubleClick()
        _ = try find("atlas.root", in: app)
        let moved = try card("audio", title: "课程讨论.m4a", in: app)
        guard moved.identifier == originalIdentity, element("selection.entry.waveform", in: app).exists,
              element("selection.entry.doc.richtext", in: app).exists
        else { throw Failure.unexpectedState("Moving the file changed its identity or collection") }
        let pdf = app.windows.firstMatch.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "atlas.card.pdf.")
        ).firstMatch
        guard pdf.waitForNonExistence(timeout: 4) else { throw Failure.unexpectedState("Unrelated PDF moved") }
        try capture(app, as: "30-world-tree-after-move")
    }


    @MainActor
    private func submitTitle(_ title: String, in app: XCUIApplication) throws {
        let input = try find("editor.title", in: app)
        input.click()
        input.typeText(title)
        let confirmation = try find("sheet.confirm", in: app)
        try click("sheet.confirm", in: app)
        guard confirmation.waitForNonExistence(timeout: 12) else {
            throw Failure.unexpectedState("Creation sheet did not close")
        }
    }

    @MainActor
    private func createAtPointedTime(in app: XCUIApplication) throws {
        let canvas = try find("atlas.canvas", in: app)
        canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.51)).rightClick()
        let command = app.menuItems.matching(NSPredicate(
            format: "title IN %@", ["在此时刻新建事件…", "New Event at This Time…"] as NSArray
        )).firstMatch
        guard command.waitForExistence(timeout: 8) else { throw Failure.unavailable("Create at pointed time") }
        command.click()
        _ = try find("editor.timelinePosition", in: app)
        try capture(app, as: "31-super-timeline-event-editor")
        try submitTitle("Maple", in: app)
        _ = try card("event", title: "Maple", in: app)
        _ = try find("atlas.reverse", in: app)
        try capture(app, as: "32-super-timeline-new-event")
    }

    @MainActor
    private func createInFocusedBranch(in app: XCUIApplication) throws {
        _ = try find("atlas.root", in: app)
        app.typeKey("n", modifierFlags: [.command, .shift])
        try submitTitle("Oak", in: app)
        _ = try card("note", title: "Oak", in: app)
        _ = try find("atlas.root", in: app)
        try click("atlas.fit", in: app)
        _ = try card("audio", title: "课程讨论.m4a", in: app)
        _ = try card("note", title: "Oak", in: app)
        try capture(app, as: "33-world-tree-new-note")
    }

    @MainActor
    private func continuousZoom(in app: XCUIApplication) throws -> String {
        let slider = try find("atlas.zoomSlider", in: app)
        guard slider.elementType == .slider, slider.isHittable else {
            throw Failure.unavailable("Timeline slider")
        }
        // Exercise nearby, non-round positions using the real system slider.
        // This supplements arbitrary-factor geometry tests; it cannot emulate a trackpad pinch.
        slider.adjust(toNormalizedSliderPosition: 0.127)
        let first = try value("atlas.zoomValue", in: app)
        let a = slider.normalizedSliderPosition
        slider.adjust(toNormalizedSliderPosition: 0.164)
        let second = try changed("atlas.zoomValue", from: first, in: app)
        let b = slider.normalizedSliderPosition
        note("\(a): \(first) → \(b): \(second)", as: "Timeline slider positions")
        guard b > a, a > 0, b < 1 else { throw Failure.unexpectedState("Slider movement") }
        return second
    }

    @MainActor
    private func measureCanvas(in app: XCUIApplication, view: String) throws {
        let window = app.windows.firstMatch
        let canvas = try find("atlas.canvas", in: app)
        guard window.exists, !canvas.frame.isEmpty, window.frame.intersects(canvas.frame) else {
            throw Failure.unexpectedState(view + " canvas outside window")
        }
        note("Window \(window.frame) · Canvas \(canvas.frame)", as: view + " viewport")
    }

    @MainActor
    private func jump(_ kind: String, in app: XCUIApplication) throws {
        try click("atlas.index", in: app)
        if kind == "audio" || kind == "pdf" {
            // The newest-first timeline also reverses the index. Filter by extension
            // so this test does not depend on how many rows fit in the popover.
            let field = try find("atlas.filter", in: app)
            field.click()
            field.typeText(kind == "audio" ? "m4a" : "pdf")
        }
        let id = "atlas.jump." + kind
        try click(id, in: app)
        guard element(id, in: app).waitForNonExistence(timeout: 6) else {
            throw Failure.unexpectedState("Open index after jumping to " + kind)
        }
        _ = try find("atlas.canvas", in: app)
    }

    @MainActor
    private func objects(_ id: String, in app: XCUIApplication) -> XCUIElementQuery {
        // The OS can restore a second window containing an unrelated selection.
        // Inspect only the main window for diagram, reader and collection state.
        // Transient popovers and sheets can also live in AppKit-owned panels.
        let transient = id == "atlas.filter" || id.hasPrefix("atlas.jump.") ||
            id.hasPrefix("sheet.") || id.hasPrefix("editor.") || id.hasPrefix("folder.")
        let root: XCUIElement = transient ? app : app.windows.firstMatch
        return root.descendants(matching: .any).matching(identifier: id)
    }

    @MainActor
    private func element(_ id: String, in app: XCUIApplication) -> XCUIElement {
        objects(id, in: app).firstMatch
    }

    @MainActor
    private func find(_ id: String, in app: XCUIApplication) throws -> XCUIElement {
        let target = element(id, in: app)
        guard app.state == .runningForeground, target.exists || target.waitForExistence(timeout: 10) else {
            throw Failure.unavailable(id)
        }
        return target
    }

    @MainActor
    private func click(_ id: String, in app: XCUIApplication) throws {
        var target = try find(id, in: app)
        if !target.isHittable {
            target = objects(id, in: app)
                .allElementsBoundByIndex.first(where: { $0.isHittable }) ?? target
        }
        guard target.isEnabled || target.wait(for: \.isEnabled, toEqual: true, timeout: 6),
              target.isHittable || target.wait(for: \.isHittable, toEqual: true, timeout: 6)
        else { throw Failure.unavailable(id + " disabled or obscured") }
        target.click()
    }

    @MainActor
    private func value(_ id: String, in app: XCUIApplication) throws -> String {
        let target = try find(id, in: app)
        let content = target.value.map { String(describing: $0) } ?? ""
        let state = [target.label, target.title, content, target.isSelected ? "selected" : ""]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        guard !state.isEmpty else { throw Failure.unavailable(id + " missing accessibility label or value") }
        return state
    }

    @MainActor
    private func changed(_ id: String, from previous: String, in app: XCUIApplication) throws -> String {
        for _ in 0..<8 {
            let current = try value(id, in: app)
            if current != previous { return current }
        }
        throw Failure.unexpectedState(id + " remained " + previous)
    }

    @MainActor
    private func note(_ text: String, as name: String) {
        let attachment = XCTAttachment(string: text)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func diagnose(_ app: XCUIApplication, step: String) {
        note(step + " · " + String(app.state.rawValue), as: "Spatial test failure")
        guard app.state == .runningForeground, app.windows.firstMatch.exists else { return }
        note(app.windows.firstMatch.debugDescription, as: "Spatial views accessibility hierarchy")
        try? capture(app, as: "Spatial test failure window")
    }

    @MainActor
    private func capture(_ app: XCUIApplication, as name: String) throws {
        let window = app.windows.firstMatch
        guard app.state == .runningForeground, window.exists else { throw Failure.noWindow }
        let attachment = XCTAttachment(screenshot: window.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
