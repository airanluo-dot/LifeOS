import Foundation
import UniformTypeIdentifiers
import XCTest

/// Opt in only through script/test-mac-model.sh. Use a fresh example, the
/// shipping app, real approvals and a test-owned model process on loopback.
final class LocalInferenceUITests: XCTestCase {
    private enum Failure: Error {
        case missing(String), unexpectedRequest, unexpectedResult, savePanel, folderNavigation, unsafeDestination, saveFailed
        case consentOffscreen, consentUnchanged, sendUnavailable
    }

    /// Inspect the exact payload displayed by the shipping approval sheet.
    /// Do not print the payload, even on failure. The two reviewers can arrive
    /// in either order but must each see only their own original and the claim.
    private func checkDelivery(_ text: String, final: Bool) throws -> String {
        typealias Fields = [String: Any]
        let invalid = Failure.unexpectedRequest
        guard let request = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? Fields,
              request["model"] as? String == "lifeos-qwen",
              Set(request.keys) == ["model", "temperature", "max_tokens", "messages",
                                    "response_format", "stream", "stream_options"],
              request["stream"] as? Bool == true, request["temperature"] is NSNumber,
              request["max_tokens"] is NSNumber,
              request["stream_options"] as? [String: Bool] == ["include_usage": true],
              let format = request["response_format"] as? Fields, format["type"] as? String == "json_schema",
              let contract = format["json_schema"] as? Fields, contract["strict"] as? Bool == true,
              contract["name"] as? String == "lifeos_findings",
              let schema = contract["schema"] as? Fields, schema["required"] as? [String] == ["findings"],
              let messages = request["messages"] as? [[String: String]],
              messages.map({ $0["role"] }) == ["system", "user"],
              messages.allSatisfy({ Set($0.keys) == ["role", "content"] }),
              let user = messages.last?["content"] else { throw invalid }
        let forbidden = ["lifeos:", "authorization:", "课程讨论.m4a", "学习计划.pdf", "周三的复习决定",
                         "私人备注", "个人安排，不参与复核。", "本周学习安排", "整理课堂问题，复习笔记。"]
        let visible = (text + user).lowercased()
        guard !forbidden.contains(where: visible.contains),
              let prompt = try? JSONSerialization.jsonObject(with: Data(user.utf8)) as? Fields,
              Set(prompt.keys) == ["role", "task", "excerpts", "citableSourceIndices", "previousResults"],
              let role = prompt["role"] as? String, let task = prompt["task"] as? String, !task.isEmpty,
              let excerpts = prompt["excerpts"] as? [Fields],
              let indices = prompt["citableSourceIndices"] as? [Int],
              let previous = prompt["previousResults"] as? [String] else { throw invalid }
        let originals = ["audio": "先试两周", "pdf": "周三晚复习", "claim": "我决定每周三晚长期复习"]
        var kinds = [String]()
        for (offset, row) in excerpts.enumerated() {
            guard Set(row.keys) == ["index", "kind", "text"], row["index"] as? Int == offset + 1,
                  let kind = row["kind"] as? String, let original = originals[kind],
                  row["text"] as? String == original else { throw invalid }
            kinds.append(kind)
        }
        if final {
            guard role == "逐条对照两位复核员的观察与原始资料，摘录证据。",
                  kinds == ["audio", "pdf", "claim"], indices == [1, 2],
                  previous.count == 1, previous[0].split(separator: "\n").count >= 2 else { throw invalid }
            return "editor"
        }
        let roles = ["audio": "根据原文核对时间范围。", "pdf": "核对日历摘录能支持的安排。"]
        guard let kind = kinds.first, roles[kind] == role, kinds == [kind, "claim"],
              indices == [1], previous.isEmpty else { throw invalid }
        return kind
    }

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
        @MainActor func read(_ element: XCUIElement) -> [String] {
            [element.label, element.title, element.value as? String ?? "",
             (element.value as? NSAttributedString)?.string ?? ""]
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

        var reviewed = Set<String>()
        @MainActor func send(_ number: Int) throws {
            if !item("control.sendOnce").waitForExistence(timeout: 8) {
                try click("control.reviewDelivery")
            }
            let sheet = app.sheets.firstMatch
            let button = sheet.buttons["control.sendOnce"]
            let grant = sheet.checkBoxes["control.allowDelivery"]
            guard sheet.waitForExistence(timeout: 10), button.waitForExistence(timeout: 10),
                  grant.waitForExistence(timeout: 10), grant.isHittable
            else { throw Failure.consentOffscreen }
            XCTAssertFalse(button.isEnabled)
            XCTAssertEqual((grant.value as? NSNumber)?.intValue ?? Int(grant.value as? String ?? ""), 0)
            let address = read(try get("control.deliveryDestination"))
            let bodies = Set(read(try get("control.deliveryBody")).filter { $0.hasPrefix("{") && $0.hasSuffix("}") })
            guard address.contains(endpoint + "/chat/completions"), bodies.count == 1,
                  let body = bodies.first else { throw Failure.unexpectedRequest }
            let worker = try checkDelivery(body, final: number == 3)
            guard reviewed.insert(worker).inserted else { throw Failure.unexpectedRequest }
            if number == 1 { capture("exact local request") }
            grant.click()
            guard ((grant.value as? NSNumber)?.intValue ?? Int(grant.value as? String ?? "")) == 1
            else { throw Failure.consentUnchanged }
            guard button.wait(for: \.isEnabled, toEqual: true, timeout: 8), button.isHittable
            else { throw Failure.sendUnavailable }
            button.click()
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
        let report = app.links.matching(NSPredicate(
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
        XCTAssertFalse(try get("control.saveExport").isEnabled)
        capture("complete export review")
        guard env["LIFEOS_EPHEMERAL_SAVE_SCOPE"] == "isolated-hosted" else {
            app.typeKey(.escape, modifierFlags: [])
            return
        }
        try verifyNativeSave(app, endpoint: endpoint) {
            try click("control.allowExport")
            try click("control.saveExport")
        }
    }

    /// The system panel belongs to the app's presentation chain, even if
    /// rendered by a separate service. Never target Finder, another application
    /// or a screen coordinate. No screenshots or clipboard operations here.
    @MainActor
    private func verifyNativeSave(_ app: XCUIApplication, endpoint: String, present: () throws -> Void) throws {
        let directory = try PrivateExportDirectory()
        var saved = false
        defer {
            if !saved { app.terminate() }
            directory.close(saved: saved)
        }
        @MainActor func element(_ root: XCUIElement, _ id: String) -> XCUIElement {
            root.descendants(matching: .any).matching(identifier: id).firstMatch
        }
        @MainActor func text(_ control: XCUIElement) -> String? {
            guard control.exists else { return nil }
            return control.value as? String ?? (control.value as? NSAttributedString)?.string
        }
        try present()
        let panel = element(app, "save-panel")
        let name = element(panel, "saveAsNameTextField")
        let go = element(app, "GoToWindow")
        guard panel.waitForExistence(timeout: 15), name.waitForExistence(timeout: 5),
              app.state == .runningForeground, !go.exists, name.isEnabled,
              let displayed = text(name), directory.displayNames.contains(displayed) else { throw Failure.savePanel }
        panel.typeKey("g", modifierFlags: [.command, .shift])
        let path = element(go, "PathTextField")
        guard go.waitForExistence(timeout: 6), path.waitForExistence(timeout: 5),
              app.state == .runningForeground, path.isHittable else { throw Failure.folderNavigation }
        path.click()
        path.typeKey("a", modifierFlags: .command)
        path.typeText(directory.path)
        guard let value = text(path), value == directory.path || value == directory.path + "/",
              app.state == .runningForeground else { throw Failure.folderNavigation }
        path.typeKey(.return, modifierFlags: [])
        guard go.waitForNonExistence(timeout: 10) else { throw Failure.folderNavigation }
        // A closed Go to Folder sheet is not proof that navigation succeeded.
        // Require the random name in the native location selector itself.
        let folder = NSPredicate(format: "value == %@ OR title == %@ OR label == %@",
                                 directory.name, directory.name, directory.name)
        let location = panel.popUpButtons.matching(folder).firstMatch
        let save = element(panel, "OKButton")
        guard location.waitForExistence(timeout: 8) || text(element(panel, "where popup")) == directory.name,
              save.waitForExistence(timeout: 5), save.wait(for: \.isEnabled, toEqual: true, timeout: 5),
              save.isHittable, app.state == .runningForeground, !go.exists,
              text(name) == displayed,
              location.exists || text(element(panel, "where popup")) == directory.name,
              directory.available else { throw Failure.unsafeDestination }
        save.click()
        // No Return, retry or Replace. Refuse any additional sheet or error.
        guard panel.waitForNonExistence(timeout: 12),
              element(app, "control.saveExport").waitForNonExistence(timeout: 12) else { throw Failure.saveFailed }
        saved = true
        let data = try directory.consume()
        try ControlExportVerifier.verify(data, endpoint: endpoint)
        let archive = XCTAttachment(data: data, uniformTypeIdentifier: UTType.json.identifier)
        archive.name = "LifeOS-Verified-Run"
        archive.lifetime = .keepAlways
        add(archive)
    }
}
