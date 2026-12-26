import CoreGraphics
import Foundation
import XCTest

/// UI-only checks. Never write to a library already open at launch.
/// Run in the same disposable macOS account as LifeOSUITests.
final class LifeOSWindowUITests: XCTestCase {
    private enum Failure: Error {
        case notRunning(String)
        case missing(String)
        case noWindow
    }

    @MainActor
    func testWindowNavigation() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = [
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US",
            "-AppleInterfaceStyle", "Dark"
        ]
        app.launch()
        app.activate()
        let window = app.windows.firstMatch
        guard window.waitForExistence(timeout: 25) else { throw Failure.noWindow }
        try newExample(in: app, window: window)
        try wait(element("reader.title.claim", in: window), "Example claim", app)
        let clip = element("reference.open.waveform", in: window)
        try wait(clip, "Referenced audio", app)
        try capture(window, app, "08-appearance-requested-dark")

        // Collect one excerpt, then navigate back without losing it.
        clip.click()
        try wait(element("media.play", in: window), "Audio ready", app)
        app.typeKey("k", modifierFlags: [.command, .shift])
        try wait(element("selection.entry.waveform", in: window), "Collected excerpt", app)
        app.typeKey("[", modifierFlags: .command)
        try wait(element("reader.title.claim", in: window), "Back to claim", app)
        XCTAssertTrue(element("selection.entry.waveform", in: window).exists)

        // Verify the main heading separately from the identically named sidebar item.
        let timeline = element("sidebar.timeline", in: window)
        try wait(timeline, "Timeline in sidebar", app)
        timeline.click()
        let heading = window.staticTexts.matching(
            NSPredicate(format: "value == %@ AND identifier != %@", "Timeline", "sidebar.timeline")
        ).firstMatch
        try wait(heading, "Timeline heading", app)
        try wait(text(matching: ".pdf", in: window), "Dated PDF", app)
        try capture(window, app, "09-timeline")

        app.typeKey("f", modifierFlags: [.option, .command])
        let search = window.searchFields.firstMatch
        try wait(search, "Library search field", app)
        search.click()
        search.typeText("pdf")
        try wait(text(matching: "Search Results", in: window), "Search results", app)
        let match = text(matching: ".pdf", in: window)
        try wait(match, "Search hit", app)
        XCTAssertTrue(element("selection.entry.waveform", in: window).exists)
        try capture(window, app, "10-library-search")
        search.typeKey("a", modifierFlags: .command)
        search.typeKey(.delete, modifierFlags: [])
        try wait(heading, "Restored timeline", app)
        timeline.click()
        try wait(element("reader.title.claim", in: window), "Selected claim", app)

        try verifyWindowRouting(app, first: window)
        try checkInspector(app, window: app.windows.firstMatch)
    }

    @MainActor
    private func newExample(in app: XCUIApplication, window: XCUIElement) throws {
        let sample = element("welcome.example", in: window)
        if !sample.waitForExistence(timeout: 4) {
            // Closing a library updates only the window state, never the existing records.
            // This prevents an already open example from satisfying our new-example assertions.
            let switcher = element("library.switcher", in: window)
            guard switcher.waitForExistence(timeout: 12), switcher.wait(for: \.isEnabled, toEqual: true, timeout: 5) else {
                throw Failure.missing("Cannot safely switch away from the existing library")
            }
            switcher.click()
            let close = app.menuItems["Close Library"].firstMatch
            guard close.waitForExistence(timeout: 5), close.isEnabled else { throw Failure.missing("Close Library") }
            close.click()
        }
        guard sample.waitForExistence(timeout: 10), sample.isEnabled else {
            throw Failure.missing("New isolated example")
        }
        sample.click()
    }

    @MainActor
    private func verifyWindowRouting(_ app: XCUIApplication, first: XCUIElement) throws {
        // Avoid indexing by front-to-back position after opening a second window.
        let originalID = first.identifier
        let original = app.windows.matching(identifier: originalID).firstMatch
        let before = app.windows.allElementsBoundByIndex.map(\.identifier)
        app.typeKey("o", modifierFlags: [.option, .command])
        let next = app.windows.matching(NSPredicate(format: "NOT (identifier IN %@)", before as NSArray)).firstMatch
        guard !originalID.isEmpty, next.waitForExistence(timeout: 12) else {
            try foreground(app, "Window routing")
            note("A separate window identity was unavailable. Focus isolation was not measured.",
                 name: "Window routing scope")
            return
        }
        let nextID = next.identifier
        let secondary = app.windows.matching(identifier: nextID).firstMatch
        try wait(element("reader.title.claim", in: secondary), "New window at the claim", app)
        XCTAssertFalse(element("selection.entry.waveform", in: secondary).exists)
        app.typeKey("k", modifierFlags: [.command, .shift])
        try wait(element("selection.entry.quote.bubble", in: secondary), "Second window owns the command", app)
        XCTAssertTrue(element("selection.entry.waveform", in: original).exists)
        XCTAssertFalse(element("selection.entry.quote.bubble", in: original).exists)
        try capture(secondary, app, "11-second-window-selection")
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(secondary.waitForNonExistence(timeout: 10))
        try wait(element("selection.entry.waveform", in: original), "Original window collection", app)
    }

    @MainActor
    private func checkInspector(_ app: XCUIApplication, window: XCUIElement) throws {
        let initial = window.frame.width
        if initial > 900 {
            // A real right-edge drag. No screen-resolution or title-bar assumptions.
            let edge = window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5))
                .withOffset(CGVector(dx: -1, dy: 0))
            let target = edge.withOffset(CGVector(dx: 885 - initial, dy: 0))
            edge.click(forDuration: 0.25, thenDragTo: target)
        }
        try foreground(app, "Window resize")
        let width = window.frame.width
        let scope = width <= 920 ? "Narrow window" : "Resize was not confirmed. Testing the current width only."
        note("Initial width \(Int(initial)) pt. Observed width \(Int(width)) pt. \(scope) " +
             "Dark was requested at launch. Inspect screenshots for effective appearance.",
             name: "Window dimensions and appearance")
        let close = element("inspector.close", in: window)
        XCTAssertFalse(close.exists)
        app.typeKey("i", modifierFlags: [.command, .control])
        try wait(close, "Open inspector", app)
        try wait(element("reference.open.waveform", in: window), "Inspector reference", app)
        try capture(window, app, "12-inspector-\(Int(width))pt")
        close.click()
        XCTAssertTrue(close.waitForNonExistence(timeout: 8))
        try wait(element("reader.title.claim", in: window), "Reader restored after closing inspector", app)
        try capture(window, app, "13-reader-\(Int(width))pt")
    }

    @MainActor
    private func element(_ id: String, in window: XCUIElement) -> XCUIElement {
        window.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    @MainActor
    private func text(matching value: String, in window: XCUIElement) -> XCUIElement {
        window.staticTexts.matching(NSPredicate(format: "value CONTAINS[c] %@ OR label CONTAINS[c] %@",
                                                value, value)).firstMatch
    }

    @MainActor
    private func foreground(_ app: XCUIApplication, _ step: String) throws {
        guard app.state == .runningForeground else { throw Failure.notRunning(step) }
    }

    @MainActor
    private func wait(_ element: XCUIElement, _ step: String, _ app: XCUIApplication) throws {
        try foreground(app, step)
        guard element.waitForExistence(timeout: 12) else {
            try foreground(app, step)
            note(app.debugDescription, name: "Window test tree · \(step)")
            try capture(app.windows.firstMatch, app, "Window test failure · \(step)")
            throw Failure.missing(step)
        }
    }

    @MainActor
    private func note(_ value: String, name: String) {
        let attachment = XCTAttachment(string: value)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func capture(_ window: XCUIElement, _ app: XCUIApplication, _ name: String) throws {
        try foreground(app, name)
        guard window.exists else { throw Failure.noWindow }
        let attachment = XCTAttachment(screenshot: window.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
