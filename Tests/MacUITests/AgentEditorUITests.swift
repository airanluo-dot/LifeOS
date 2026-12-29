import Foundation
import XCTest

/// Uses only an isolated example. Cancels discovery before sending any request.
/// No credentials, external providers or personal library windows are captured.
final class AgentEditorUITests: XCTestCase {
    private enum Failure: Error { case missing(String) }

    @MainActor
    func testCreateConfigureDuplicateAndEdit() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        app.activate()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 25))
        let example = candidate("welcome.example", app)
        if example.waitForExistence(timeout: 3) {
            example.click()
        } else {
            app.menuBars.menuBarItems["File"].click()
            try item("library.example", title: "Try a Separate Example", app)
        }
        _ = try element("reader.title.claim", app)
        _ = try element("reference.open.waveform", app)
        app.typeKey("3", modifierFlags: [.command, .option])
        try click("control.new", app)
        try item("control.newAgent", title: "New Agent…", app)
        try replace("agent.name", "Synthetic Reader", app)
        try replace("agent.role", "Evidence reviewer", app)
        try replace("agent.task", "Report the trial period with sources.", app)

        try tab("model", title: "Model", app)
        try click("agent.provider", app)
        try item("agent.provider.lmStudio", title: "LM Studio", app)
        let save = try element("agent.save", app)
        XCTAssertFalse(save.isEnabled)
        try replace("agent.model", "local-synthetic-fixture", app)
        XCTAssertFalse(save.isEnabled)
        try click("agent.discover", app)
        _ = try element("agent.connectionAddress", app)
        try click("agent.connectionCancel", app)
        try click("agent.connection", app)
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: true, timeout: 6))
        try tab("sources", title: "Sources & Memory", app)
        try click("agent.limitSelection", app)
        try click("agent.addPin", app)
        try click("agent.candidate", app)
        try click("agent.pinConfirm", app)
        try click("agent.remember", app)
        try tab("tools", title: "Tools", app)
        try click("agent.tool.lifeos_read", app)
        try tab("limits", title: "Limits", app)
        try replace("agent.bytes", "0", app)
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: false, timeout: 6))
        try replace("agent.bytes", "8192", app)
        try click("agent.save", app)
        XCTAssertTrue(save.waitForNonExistence(timeout: 15))

        try click("control.copyAgent", app)
        try replace("agent.name", "Synthetic Copy", app)
        try tab("model", title: "Model", app)
        try click("agent.provider", app)
        try item("agent.provider.source", title: "Compare source wording", app)
        try click("agent.save", app)
        XCTAssertTrue(save.waitForNonExistence(timeout: 15))

        try click("control.editAgent", app)
        let title = try element("agent.name", app)
        XCTAssertEqual(title.value as? String, "Synthetic Copy")
        try replace("agent.name", "Edited Synthetic Copy", app)
        try tab("sources", title: "Sources & Memory", app)
        _ = try element("agent.pin", app)
        let attachment = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        attachment.name = "Agent Editor · pinned synthetic source"
        attachment.lifetime = .keepAlways
        add(attachment)
        try click("agent.save", app)
        XCTAssertTrue(save.waitForNonExistence(timeout: 15))
    }

    @MainActor
    private func candidate(_ id: String, _ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    @MainActor
    private func element(_ id: String, _ app: XCUIApplication) throws -> XCUIElement {
        let view = candidate(id, app)
        guard view.waitForExistence(timeout: 12) else { throw Failure.missing(id) }
        return view
    }

    @MainActor
    private func click(_ id: String, _ app: XCUIApplication) throws {
        let view = try element(id, app)
        guard view.wait(for: \.isEnabled, toEqual: true, timeout: 6) else { throw Failure.missing(id) }
        view.click()
    }

    @MainActor
    private func replace(_ id: String, _ text: String, _ app: XCUIApplication) throws {
        let field = try element(id, app)
        field.click()
        app.typeKey("a", modifierFlags: .command)
        field.typeText(text)
    }

    @MainActor
    private func item(_ id: String, title: String, _ app: XCUIApplication) throws {
        let query = NSPredicate(format: "identifier == %@ OR title == %@ OR label == %@", id, title, title)
        let entry = app.menuItems.matching(query).firstMatch
        guard entry.waitForExistence(timeout: 8) else { throw Failure.missing(id) }
        entry.click()
    }

    @MainActor
    private func tab(_ key: String, title: String, _ app: XCUIApplication) throws {
        let tabs = try element("agent.tabs", app)
        let query = NSPredicate(format: "identifier == %@ OR title == %@ OR label == %@",
                                "agent.tab." + key, title, title)
        let button = tabs.descendants(matching: .any).matching(query).firstMatch
        guard button.waitForExistence(timeout: 6) else { throw Failure.missing(key) }
        button.click()
    }
}
