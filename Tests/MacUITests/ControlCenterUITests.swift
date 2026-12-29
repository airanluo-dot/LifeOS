import XCTest

/// Always create an isolated synthetic library through the shipping UI. This
/// path tests deterministic comparison and does not require an inference server.
final class ControlCenterUITests: XCTestCase {
    private enum Failure: Error { case unavailable(String) }

    @MainActor
    func testStudyWorkflowWithHumanDecision() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        app.activate()
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 30))

        @MainActor func item(_ id: String) -> XCUIElement {
            app.descendants(matching: .any).matching(identifier: id).firstMatch
        }
        @MainActor func require(_ id: String, timeout: TimeInterval = 12) throws -> XCUIElement {
            let element = item(id)
            guard element.waitForExistence(timeout: timeout) else { throw Failure.unavailable(id) }
            return element
        }
        @MainActor func press(_ id: String) throws {
            let element = try require(id)
            guard element.wait(for: \.isEnabled, toEqual: true, timeout: 6) else { throw Failure.unavailable(id) }
            if !element.isHittable {
                let pane = app.scrollViews.containing(.any, identifier: id).firstMatch
                if pane.exists {
                    for _ in 0..<8 where !element.isHittable {
                        pane.scroll(byDeltaX: 0, deltaY: element.frame.midY > pane.frame.midY ? -170 : 170)
                    }
                }
            }
            element.click()
        }
        @MainActor func mode(_ key: String, title: String) throws {
            let tabs = try require("control.runMode")
            let match = NSPredicate(format: "identifier == %@ OR title == %@ OR label == %@",
                                    "control.mode." + key, title, title)
            let tab = tabs.descendants(matching: .any).matching(match).firstMatch
            guard tab.waitForExistence(timeout: 8) else { throw Failure.unavailable(key) }
            tab.click()
        }
        @MainActor func capture(_ title: String) {
            let photo = XCTAttachment(screenshot: window.screenshot())
            photo.name = title
            photo.lifetime = .keepAlways
            add(photo)
        }

        if item("welcome.example").waitForExistence(timeout: 4) {
            try press("welcome.example")
        } else {
            try press("library.switcher")
            let example = app.menuItems["体验独立示例"].firstMatch
            guard example.waitForExistence(timeout: 8) else { throw Failure.unavailable("example library") }
            example.click()
        }
        _ = try require("reader.title.claim", timeout: 20)
        _ = try require("reference.open.waveform")
        app.typeKey("3", modifierFlags: [.option, .command])
        try press("control.tryStudy")
        let install = try require("control.install")
        XCTAssertFalse(install.isEnabled)
        try press("control.acceptImport")
        try press("control.install")
        _ = try require("control.editWorkflow")
        capture("Control Center · imported study definition")
        try press("control.editWorkflow")
        try press("workflow.fit")
        _ = try require("workflow.tile.condition")
        capture("Workflow Editor · three agents and branch routes")
        try press("workflow.inspectorToggle")
        try press("workflow.fit")
        _ = try require("workflow.tile.condition")
        capture("Workflow Editor · focused overview")
        try press("workflow.cancel")
        XCTAssertTrue(item("workflow.editor").waitForNonExistence(timeout: 10))
        try press("control.runWorkflow")
        try press("control.exampleInputs")
        XCTAssertTrue(try require("control.prepare").wait(for: \.isEnabled, toEqual: true, timeout: 6))
        capture("Control Center · pinned example inputs")
        try press("control.prepare")
        try press("control.approveRun")
        try press("control.grantRead")
        try press("control.grantWrite")
        let start = try require("control.start")
        XCTAssertFalse(start.isEnabled)
        try press("control.grant.lifeos_search")
        capture("Control Center · approved inputs and tools")
        try press("control.start")
        _ = try require("control.awaitingDecision", timeout: 30)
        capture("Control Center · running tree at the human decision")
        try press("control.approveRun")
        _ = try require("control.grantDecision")
        XCTAssertFalse(item("control.grant.lifeos_search").exists)
        try press("control.grantDecision")
        try press("control.grantRead")
        try press("control.grantWrite")
        try press("control.start")
        _ = try require("control.completed", timeout: 30)
        capture("Control Center · completed and skipped branches")
        try press("control.findRun")
        let finder = try require("control.findText")
        finder.click()
        finder.typeText("absent-42")
        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "control.runMatch.")).firstMatch
        XCTAssertTrue(row.waitForNonExistence(timeout: 8))
        try press("control.clearRunFilters")
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        finder.click()
        finder.typeText("lifeos_search")
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        row.click()
        capture("Control Center · find by tool receipt")
        try press("control.openMatch")
        XCTAssertTrue(finder.waitForNonExistence(timeout: 8))
        _ = try require("control.completed")
        try press("control.history")
        let count = try require("control.historyCount")
        let initial = [count.label, count.title, count.value as? String ?? ""].joined()
        XCTAssertTrue(initial.contains("12"))
        try press("control.historyEarlier")
        XCTAssertTrue(count.waitForExistence(timeout: 10))
        let expanded = [count.label, count.title, count.value as? String ?? ""].joined()
        XCTAssertFalse(expanded.isEmpty)
        XCTAssertNotEqual(initial, expanded)
        capture("Control Center · checkpoint history")
        try press("control.historyClose")
        try mode("receipts", title: "回执")
        let call = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "control.call.")).firstMatch
        XCTAssertTrue(call.waitForExistence(timeout: 8))
        capture("Control Center · submitted receipts")
        try mode("usage", title: "用量")
        _ = try require("control.usage")
        capture("Control Center · local comparison budget")
        try press("control.runExport")
        let full = app.menuItems["运行及全部产物…"].firstMatch
        if full.waitForExistence(timeout: 3) { full.click() }
        else { try press("control.exportRun") }
        _ = try require("control.format")
        XCTAssertFalse(try require("control.saveExport").isEnabled)
        capture("Control Center · review a full workflow export")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(item("control.format").waitForNonExistence(timeout: 8))
        try mode("outputs", title: "产物")
        let output = app.links.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND (label CONTAINS %@ OR title CONTAINS %@)",
            "control.pin.", "生成引证报告", "生成引证报告")).firstMatch
        guard output.waitForExistence(timeout: 12) else { throw Failure.unavailable("report output") }
        capture("Control Center · outputs with fixed revisions")
        output.click()
        _ = try require("reader.title.artifact")
        _ = try require("reader.report")
        capture("Control Center · report and origin")
        try press("control.origin")
        _ = try require("control.completed")
        try mode("outputs", title: "产物")
        guard output.waitForExistence(timeout: 12) else { throw Failure.unavailable("return to report") }
        output.click()
        let report = try require("reader.report")
        let citation = report.descendants(matching: .link)
            .matching(NSPredicate(format: "label == %@", "[1]")).firstMatch
        guard citation.waitForExistence(timeout: 10) else { throw Failure.unavailable("audio citation") }
        XCTAssertTrue(citation.identifier.hasPrefix("lifeos://library/"))
        XCTAssertTrue(citation.identifier.contains("fragment="))
        if citation.isEnabled { citation.click() }
        else { citation.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click() }
        _ = try require("reader.title.audio")
        let position = try require("reader.location")
        let text = [position.label, position.title, position.value as? String ?? ""].joined(separator: " ")
        XCTAssertTrue(text.contains("1:15") && text.contains("1:20"))
        _ = try require("media.play")
        capture("Control Center · original second audio clip")
    }
}
