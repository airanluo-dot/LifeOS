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
        XCTAssertTrue(candidate("control.runWorkflow", app).waitForExistence(timeout: 10))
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
