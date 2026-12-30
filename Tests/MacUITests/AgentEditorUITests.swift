import Darwin
import Foundation
import XCTest

/// Uses an isolated example and a test-owned, numeric loopback endpoint.
/// No credentials, external providers or personal library windows are captured.
final class AgentEditorUITests: XCTestCase {
    private enum Failure: Error { case missing(String) }

    @MainActor
    private func openLMStudioDraft() throws -> XCUIApplication {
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
        return app
    }

    @MainActor
    func testCreateConfigureDuplicateAndEdit() throws {
        let app = try openLMStudioDraft()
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
    func testApprovedXPCDiscoveryOnlyReadsTheLoopbackModelList() throws {
        let service = try DiscoveryFixture()
        try service.require(.idle)
        let app = try openLMStudioDraft()
        // A lookalike host cannot turn the local provider into a cloud request.
        // Inspect the disabled control only. Never submit the invalid address.
        try replace("agent.endpoint", "https://127.0.0.1.invalid/v1", app)
        let discover = try element("agent.discover", app)
        XCTAssertTrue(discover.wait(for: \.isEnabled, toEqual: false, timeout: 6))
        try replace("agent.endpoint", service.root, app)
        let endpoint = try element("agent.endpoint", app)
        let model = try element("agent.model", app)
        let save = try element("agent.save", app)
        let preview = candidate("agent.connectionAddress", app)
        let url = service.root + "/models"

        @MainActor func reviewRequest(_ expected: DiscoveryFixture.State) throws {
            try click("agent.discover", app)
            let address = try element("agent.connectionAddress", app)
            let texts = [address.label, address.title, address.value as? String ?? "",
                         (address.value as? NSAttributedString)?.string ?? ""]
            guard texts.contains(url) else { throw Failure.missing("Exact discovery address") }
            try service.require(expected)
        }

        // Merely showing or declining the approval must not open a socket.
        try reviewRequest(.idle)
        try captureSheet("31-loopback-discovery-approval", button: "agent.connectionConfirm", app)
        try click("agent.connectionCancel", app)
        XCTAssertTrue(preview.waitForNonExistence(timeout: 8))
        try service.require(.idle)

        // Hold the first approved GET open while cancelling from the sheet.
        // A stale request must not choose a model or satisfy the next approval.
        try reviewRequest(.idle)
        try click("agent.connectionConfirm", app)
        try service.wait(for: .held)
        try click("agent.connectionCancel", app)
        XCTAssertTrue(preview.waitForNonExistence(timeout: 8))
        try service.wait(for: .cancelled)
        XCTAssertTrue((model.value as? String ?? "").isEmpty)
        XCTAssertEqual(endpoint.value as? String, service.root)
        XCTAssertFalse(candidate("agent.useModel", app).exists)

        try reviewRequest(.cancelled)
        try click("agent.connectionConfirm", app)
        try service.wait(for: .complete)
        let use = try element("agent.useModel", app)
        XCTAssertFalse(use.isEnabled)
        for name in service.models {
            let match = NSPredicate(format: "label == %@ OR title == %@ OR value == %@", name, name, name)
            let row = app.descendants(matching: .any).matching(match).firstMatch
            guard row.waitForExistence(timeout: 6) else { throw Failure.missing("Discovery result") }
            if name == service.selection { row.click() }
        }
        XCTAssertTrue(use.wait(for: \.isEnabled, toEqual: true, timeout: 6))
        try captureSheet("32-loopback-discovery-selection", button: "agent.useModel", app)
        use.click()
        XCTAssertTrue(preview.waitForNonExistence(timeout: 8))
        XCTAssertEqual(model.value as? String, service.selection)
        XCTAssertEqual(endpoint.value as? String, service.root)

        // Choosing a returned ID does not authorize inference.
        XCTAssertFalse(save.isEnabled)
        try click("agent.connection", app)
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: true, timeout: 6))
        try click("agent.connection", app)
        XCTAssertTrue(save.wait(for: \.isEnabled, toEqual: false, timeout: 6))
        try click("agent.connection", app)
        try click("agent.save", app)
        XCTAssertTrue(save.waitForNonExistence(timeout: 15))
        try service.require(.complete)
    }

    @MainActor
    private func captureSheet(_ name: String, button: String, _ app: XCUIApplication) throws {
        let sheets = app.sheets.containing(.button, identifier: button).allElementsBoundByIndex
        let panel = sheets.min { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
            ?? app.windows.containing(.button, identifier: button).firstMatch
        guard panel.exists, !panel.frame.isEmpty else { throw Failure.missing(button) }
        let photo = XCTAttachment(screenshot: panel.screenshot())
        photo.name = name
        photo.lifetime = .keepAlways
        add(photo)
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

/// The signed test runner is an outbound client only. The independent driver
/// owns both loopback listeners. This socket reads a single status byte, never
/// headers, request content, a key or an instruction to change fixture state.
private struct DiscoveryFixture {
    enum State: UInt8 {
        case idle = 0, held = 1, cancelled = 0x81, complete = 2, receiving = 0xFE
    }
    private enum Failure: Error { case configuration, socket, timeout, rejected, unexpectedState }
    private let statusPort: UInt16
    let root: String
    let selection: String
    var models: [String] { ["synthetic-draft", selection] }

    init() throws {
        let env = ProcessInfo.processInfo.environment
        let endpoint = env["LIFEOS_DISCOVERY_PORT"]
        let status = env["LIFEOS_DISCOVERY_STATUS"]
        if endpoint == nil && status == nil {
            throw XCTSkip("Run Tools/test_mac_ui.py to supply the isolated discovery fixture.")
        }
        guard let endpoint, let port = UInt16(endpoint), port >= 1024, String(port) == endpoint,
              let status, let observer = UInt16(status), observer >= 1024, String(observer) == status,
              observer != port else { throw Failure.configuration }
        statusPort = observer
        root = "http://127.0.0.1:\(port)/v1"
        selection = "synthetic-reader-\(port)"
    }

    func require(_ expected: State) throws {
        guard try readState() == expected else { throw Failure.unexpectedState }
    }

    func wait(for expected: State) throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while ContinuousClock.now < deadline {
            let current = try readState()
            if current == expected { return }
            switch (expected, current) {
            case (.held, .idle), (.held, .receiving), (.cancelled, .held),
                 (.complete, .cancelled), (.complete, .receiving):
                Thread.sleep(forTimeInterval: 0.05)
            default:
                throw Failure.unexpectedState
            }
        }
        throw Failure.timeout
    }

    private func readState() throws -> State {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.socket }
        defer { Darwin.close(fd) }
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw Failure.socket }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = statusPort.bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, length) == 0 || errno == EINPROGRESS
            }
        }
        guard connected else { throw Failure.socket }
        var ready = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&ready, 1, 2_000) > 0 else { throw Failure.timeout }
        var byte: UInt8 = 0
        guard Darwin.recv(fd, &byte, 1, 0) == 1 else { throw Failure.socket }
        guard let state = State(rawValue: byte) else { throw Failure.rejected }
        return state
    }
}
