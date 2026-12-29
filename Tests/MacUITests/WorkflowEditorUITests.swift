import Foundation
import XCTest

/// Exercise real menu commands, editable nodes, a dependency and graph history.
/// Use a disposable macOS account. Never attach the desktop or an existing library.
final class WorkflowEditorUITests: XCTestCase {
    private enum Failure: Error {
        case missing(String)
        case noExample
    }

    @MainActor
    func testCreateConnectedWorkflow() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        app.activate()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 25))
        try newExample(app)
        app.typeKey("3", modifierFlags: [.command, .option])
        try click("control.new", app)
        try menuItem("control.newWorkflow", titles: ["New Workflow…", "New Workflow", "Workflow…"], app)
        let name = try element("workflow.name", app)
        name.click()
        app.typeKey("a", modifierFlags: .command)
        name.typeText("Study Gate")
        try click("workflow.firstApproval", app)
        let question = try element("workflow.question", app)
        question.click()
        question.typeText("Review the synthetic sources?")
        try click("workflow.add", app)
        try menuItem("workflow.add.map", titles: ["Map Values"], app)
        _ = try element("workflow.transform", app)
        try click("workflow.connect", app)
        try menuItem("workflow.connect.approval", titles: ["Human Approval 1"], app)
        let mapping = try element("workflow.mapping", app)
        mapping.click()
        try menuItem("workflow.mapping.output", titles: ["Output Text"], app)
        try click("workflow.undo", app)
        let redo = try element("workflow.redo", app)
        XCTAssertTrue(redo.wait(for: \.isEnabled, toEqual: true, timeout: 6))
        redo.click()
        try click("workflow.arrange", app)
        try click("workflow.fit", app)
        _ = try element("workflow.tile.map", app)
        _ = try element("workflow.tile.approval", app)
        _ = try element("workflow.editor", app)
        let picture = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        picture.name = "Workflow Editor · mapping to a human decision"
        picture.lifetime = .keepAlways
        add(picture)
        let save = try element("workflow.save", app)
        XCTAssertTrue(save.isEnabled)
        save.click()
        XCTAssertTrue(save.waitForNonExistence(timeout: 15))
        try click("control.editWorkflow", app)
        let reopened = try element("workflow.name", app)
        XCTAssertEqual(reopened.value as? String, "Study Gate")
        _ = try element("workflow.tile.map", app)
        _ = try element("workflow.tile.approval", app)
        let savedQuestion = try element("workflow.question", app)
        XCTAssertEqual(savedQuestion.value as? String, "Review the synthetic sources?")
        try click("workflow.cancel", app)
        XCTAssertTrue(reopened.waitForNonExistence(timeout: 10))
        try click("control.runWorkflow", app)
        try click("control.exampleInputs", app)
        try click("control.prepare", app)
        try click("control.approveRun", app)
        try click("control.grantRead", app)
        try click("control.grantWrite", app)
        try click("control.start", app)
        _ = try element("control.awaitingDecision", app)

        // A user-designed workflow has now persisted its mapped output and
        // stopped. A fresh application process must reopen that very gate.
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 15))
        app.launch()
        app.activate()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 25))
        _ = try element("library.switcher", app)
        app.typeKey("3", modifierFlags: [.command, .option])
        _ = try element("control.awaitingDecision", app)
        try click("control.approveRun", app)
        let values = try element("control.gateValue.0", app)
        let mapped = [values.label, values.title, values.value as? String ?? ""].joined()
        XCTAssertTrue(mapped.contains("先试两周"))
        XCTAssertTrue(mapped.contains("周三晚复习"))
        XCTAssertFalse(try element("control.start", app).isEnabled)
        try click("control.grantDecision", app)
        try click("control.grantRead", app)
        XCTAssertFalse(try element("control.start", app).isEnabled)
        try click("control.grantWrite", app)
        try click("control.start", app)
        _ = try element("control.completed", app)
        let result = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        result.name = "Workflow Editor · completed after reopening the application"
        result.lifetime = .keepAlways
        add(result)
    }

    @MainActor
    private func candidate(_ id: String, _ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    @MainActor
    private func element(_ id: String, _ app: XCUIApplication) throws -> XCUIElement {
        let item = candidate(id, app)
        guard item.waitForExistence(timeout: 10) else { throw Failure.missing(id) }
        return item
    }

    @MainActor
    private func click(_ id: String, _ app: XCUIApplication) throws {
        let item = try element(id, app)
        guard item.wait(for: \.isEnabled, toEqual: true, timeout: 6) else { throw Failure.missing(id) }
        if !item.isHittable {
            let scroll = app.scrollViews.containing(.any, identifier: id).firstMatch
            if scroll.exists {
                for _ in 0..<8 where !item.isHittable {
                    scroll.scroll(byDeltaX: 0, deltaY: item.frame.midY > scroll.frame.midY ? -170 : 170)
                }
            }
        }
        item.click()
    }

    @MainActor
    private func menuItem(_ id: String, titles: [String], _ app: XCUIApplication) throws {
        let query = NSPredicate(format: "identifier == %@ OR title IN %@ OR label IN %@",
                                id, titles as NSArray, titles as NSArray)
        let item = app.menuItems.matching(query).firstMatch
        guard item.waitForExistence(timeout: 8), item.isEnabled else { throw Failure.missing(id) }
        item.click()
    }

    @MainActor
    private func newExample(_ app: XCUIApplication) throws {
        let welcome = candidate("welcome.example", app)
        if welcome.waitForExistence(timeout: 3) {
            welcome.click()
        } else {
            let file = app.menuBars.menuBarItems["File"].firstMatch
            guard file.waitForExistence(timeout: 10) else { throw Failure.noExample }
            file.click()
            try menuItem("library.example", titles: ["Try a Separate Example"], app)
        }
        guard candidate("reader.title.claim", app).waitForExistence(timeout: 15),
              candidate("reference.open.waveform", app).waitForExistence(timeout: 10)
        else { throw Failure.noExample }
    }
}
