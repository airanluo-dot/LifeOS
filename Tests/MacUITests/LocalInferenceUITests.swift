import Foundation
import XCTest

/// Opt in only through script/test-mac-model.sh. Use a fresh example, the
/// shipping app, real approvals and a test-owned model process on loopback.
final class LocalInferenceUITests: XCTestCase {
    private enum Failure: Error { case missing(String), unexpectedRequest, unexpectedResult }

    @MainActor
    func testThreeLocalAgentsProduceTraceableEvidence() throws {
        let env = ProcessInfo.processInfo.environment
        guard let raw = env["LIFEOS_LOCAL_TEST_PORT"], let port = UInt16(raw), port >= 1024 else {
            throw XCTSkip("No verified local model server requested for this test.")
        }
        let endpoint = "http://127.0.0.1:\(port)/v1"
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        app.activate()
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 30))

        @MainActor func item(_ id: String) -> XCUIElement {
            app.descendants(matching: .any).matching(identifier: id).firstMatch
        }
        @MainActor func get(_ id: String, _ timeout: TimeInterval = 12) throws -> XCUIElement {
            let result = item(id)
            guard result.waitForExistence(timeout: timeout) else { throw Failure.missing(id) }
            return result
        }
        @MainActor func click(_ id: String) throws {
            let target = try get(id)
            guard target.wait(for: \.isEnabled, toEqual: true, timeout: 8) else { throw Failure.missing(id) }
            if !target.isHittable {
                let scroll = app.scrollViews.containing(.any, identifier: id).firstMatch
                if scroll.exists {
                    for _ in 0..<20 where !target.isHittable {
                        scroll.scroll(byDeltaX: 0, deltaY: target.frame.midY > scroll.frame.midY ? -270 : 270)
                    }
                }
            }
            target.click()
        }
        @MainActor func choose(_ id: String, _ title: String) throws {
            let match = NSPredicate(format: "identifier == %@ OR title == %@ OR label == %@", id, title, title)
            let option = app.menuItems.matching(match).firstMatch
            guard option.waitForExistence(timeout: 10), option.isEnabled else { throw Failure.missing(id) }
            option.click()
        }
        @MainActor func replace(_ id: String, with text: String) throws {
            let field = try get(id)
            field.click()
            app.typeKey("a", modifierFlags: .command)
            field.typeText(text)
            XCTAssertEqual(field.value as? String, text)
        }
        @MainActor func read(_ element: XCUIElement) -> String {
            [element.label, element.title, element.value as? String ?? "",
             (element.value as? NSAttributedString)?.string ?? ""].joined(separator: " ")
        }
        @MainActor func capture(_ name: String) {
            let image = XCTAttachment(screenshot: window.screenshot())
            image.name = "Local inference · " + name
            image.lifetime = .keepAlways
            add(image)
        }

        if item("welcome.example").waitForExistence(timeout: 4) {
            try click("welcome.example")
        } else {
            app.menuBars.menuBarItems["File"].click()
            try choose("library.example", "Try a Separate Example")
        }
        _ = try get("reader.title.claim", 25)
        _ = try get("reference.open.waveform")
        app.typeKey("3", modifierFlags: [.option, .command])
        try click("control.new")
        try choose("control.newAgent", "New Agent…")
        try replace("agent.name", with: "Local review")
        let tabs = try get("agent.tabs")
        let predicate = NSPredicate(format: "identifier == %@ OR title == %@ OR label == %@",
                                    "agent.tab.model", "Model", "Model")
        let tab = tabs.descendants(matching: .any).matching(predicate).firstMatch
        guard tab.waitForExistence(timeout: 8) else { throw Failure.missing("Model settings") }
        tab.click()
        try click("agent.provider")
        try choose("agent.provider.compatible", "OpenAI-compatible API")
        try replace("agent.endpoint", with: endpoint)
        try replace("agent.model", with: "lifeos-qwen")
        try click("agent.connection")
        try click("agent.save")
        try click("control.studyProfile")
        try click("control.acceptImport")
        try click("control.install")
        try click("control.runWorkflow")
        try click("control.exampleInputs")
        try click("control.prepare")

        @MainActor func approve(_ gate: Bool) throws {
            try click("control.approveRun")
            try click(gate ? "control.grantDecision" : "control.grant.lifeos_search")
            try click("control.grantRead")
            try click("control.grantWrite")
            XCTAssertFalse(try get("control.start").isEnabled)
            XCTAssertFalse(item("control.grantRemote").exists)
            try click("control.grantLocal")
            try click("control.start")
            XCTAssertTrue(item("control.start").waitForNonExistence(timeout: 10))
        }

        @MainActor func send(_ number: Int) throws {
            if !item("control.sendOnce").waitForExistence(timeout: 8) {
                try click("control.reviewDelivery")
            }
            let button = try get("control.sendOnce")
            XCTAssertFalse(button.isEnabled)
            let address = read(try get("control.deliveryDestination"))
            let body = read(try get("control.deliveryBody"))
            guard address.contains(endpoint + "/chat/completions"), body.contains("lifeos-qwen"),
                  body.contains("findings"), !body.contains("lifeos://"),
                  !body.lowercased().contains("authorization:") else { throw Failure.unexpectedRequest }
            if number == 1 { capture("exact local request") }
            try click("control.allowDelivery")
            try click("control.sendOnce")
            // A second worker may already be awaiting consent.
            _ = button.waitForNonExistence(timeout: 4)
        }

        try approve(false)
        try send(1)
        try send(2)
        _ = try get("control.awaitingDecision", 180)
        capture("separate source checks")
        try approve(true)
        try send(3)
        _ = try get("control.completed", 180)

        @MainActor func mode(_ key: String, _ title: String) throws {
            let group = try get("control.runMode")
            let predicate = NSPredicate(format: "identifier == %@ OR title == %@ OR label == %@",
                                        "control.mode." + key, title, title)
            let tab = group.descendants(matching: .any).matching(predicate).firstMatch
            guard tab.waitForExistence(timeout: 8) else { throw Failure.missing(title) }
            tab.click()
        }
        try mode("usage", "Usage")
        _ = try get("control.usage")
        capture("token usage")
        try mode("outputs", "Outputs")
        let report = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND (label CONTAINS %@ OR title CONTAINS %@)",
            "control.pin.", "生成引证报告", "生成引证报告")).firstMatch
        guard report.waitForExistence(timeout: 12) else { throw Failure.missing("Report") }
        report.click()
        _ = try get("reader.title.artifact")
        let article = try get("reader.report")
        for caption in ["[1]", "[2]"] {
            let link = article.descendants(matching: .link)
                .matching(NSPredicate(format: "label == %@", caption)).firstMatch
            guard link.waitForExistence(timeout: 10), link.identifier.hasPrefix("lifeos://library/"),
                  link.identifier.contains("fragment=") else { throw Failure.unexpectedResult }
        }
        capture("evidence with pinned citations")
        try click("control.origin")
        _ = try get("control.completed")
        try click("control.runExport")
        try choose("control.exportRun", "Run with All Outputs…")
        _ = try get("control.format")
        capture("complete export review")
        app.typeKey(.escape, modifierFlags: [])
    }
}
