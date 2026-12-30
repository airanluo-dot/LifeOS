import Foundation
import XCTest

/// Run in a disposable account. The test creates a separate synthetic example
/// and dismisses GitHub review before any request is authorized.
final class ControlResourcesUITests: XCTestCase {
    private enum Failure: Error { case missing(String), missingFixture }

    @MainActor
    func testToolRevocationAndRepositoryReview() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        app.activate()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 25))
        try isolate(app)
        app.typeKey("3", modifierFlags: [.command, .option])
        try section("tools", title: "Tools", in: app)
        let read = "control.tools.toggle.lifeos_read"
        try click(read, in: app)
        try click("control.tools.confirm", in: app)
        let enable = try element(read, in: app)
        XCTAssertTrue(enable.wait(for: \.isEnabled, toEqual: true, timeout: 8))
        enable.click()
        let approval = try element("control.tools.confirm", in: app)
        XCTAssertFalse(approval.isEnabled)
        try click("control.tools.grant.readSelection", in: app)
        XCTAssertTrue(approval.wait(for: \.isEnabled, toEqual: true, timeout: 6))
        approval.click()
        _ = try element(read, in: app)

        try section("knowledge", title: "Knowledge", in: app)
        try click("control.knowledge.github", in: app)
        let review = try element("control.knowledge.review", in: app)
        XCTAssertFalse(review.isEnabled)
        for (key, value) in [("name", "Synthetic"), ("owner", "fixture"), ("repository", "lessons"),
                             ("ref", "codex/review"), ("subdirectory", "Docs")] {
            let field = try element("control.knowledge." + key, in: app)
            field.click()
            field.typeText(value)
        }
        XCTAssertTrue(review.wait(for: \.isEnabled, toEqual: true, timeout: 8))
        review.click()
        let destination = try element("control.knowledge.endpoint", in: app)
        let description = (destination.value as? String ?? "") + destination.label
        XCTAssertTrue(description.contains("fixture/lessons"))
        XCTAssertTrue(description.contains("codex/review"))
        _ = try element("control.knowledge.approve", in: app)
        let image = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        image.name = "GitHub read approval · synthetic · no connection"
        image.lifetime = .keepAlways
        add(image)
        try click("control.knowledge.decline", in: app)
        _ = try element("control.knowledge.local", in: app)
        XCTAssertFalse(match("control.knowledge.sync", in: app).exists)
    }

    @MainActor
    private func isolate(_ app: XCUIApplication) throws {
        let example = match("welcome.example", in: app)
        if example.waitForExistence(timeout: 3) {
            example.click()
        } else {
            let file = app.menuBars.menuBarItems["File"].firstMatch
            guard file.waitForExistence(timeout: 10) else { throw Failure.missingFixture }
            file.click()
            let item = app.menuItems.matching(NSPredicate(
                format: "identifier == %@ OR title == %@", "library.example", "Try a Separate Example"
            )).firstMatch
            guard item.waitForExistence(timeout: 8), item.isEnabled else { throw Failure.missingFixture }
            item.click()
        }
        guard match("reader.title.claim", in: app).waitForExistence(timeout: 15),
              match("reference.open.waveform", in: app).waitForExistence(timeout: 12)
        else { throw Failure.missingFixture }
    }

    @MainActor
    private func section(_ name: String, title: String, in app: XCUIApplication) throws {
        let target = match("control.section." + name, in: app)
        let menu = match("control.sections", in: app)
        if !target.exists, menu.waitForExistence(timeout: 2) {
            menu.click()
            let query = NSPredicate(format: "identifier == %@ OR label == %@ OR title == %@",
                                    "control.section." + name, title, title)
            let item = app.menuItems.matching(query).firstMatch
            guard item.waitForExistence(timeout: 8), item.isEnabled else { throw Failure.missing(title) }
            item.click()
            return
        }
        if target.waitForExistence(timeout: 10), target.wait(for: \.isEnabled, toEqual: true, timeout: 6) {
            target.click()
            return
        }
        let button = app.buttons.matching(NSPredicate(format: "label == %@ OR title == %@", title, title)).firstMatch
        guard button.waitForExistence(timeout: 5), button.isEnabled else { throw Failure.missing(title) }
        button.click()
    }

    @MainActor
    private func match(_ id: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    @MainActor
    private func element(_ id: String, in app: XCUIApplication) throws -> XCUIElement {
        let value = match(id, in: app)
        guard value.waitForExistence(timeout: 12) else { throw Failure.missing(id) }
        return value
    }

    @MainActor
    private func click(_ id: String, in app: XCUIApplication) throws {
        let value = try element(id, in: app)
        guard value.wait(for: \.isEnabled, toEqual: true, timeout: 8) else { throw Failure.missing(id) }
        value.click()
    }
}
