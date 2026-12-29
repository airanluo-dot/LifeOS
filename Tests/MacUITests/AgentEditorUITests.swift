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
        let app = try openLMStudioDraft()
        let service = try DiscoveryFixture()
        defer { service.close() }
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

        @MainActor func reviewRequest() throws {
            try click("agent.discover", app)
            let address = try element("agent.connectionAddress", app)
            let texts = [address.label, address.title, address.value as? String ?? "",
                         (address.value as? NSAttributedString)?.string ?? ""]
            guard texts.contains(url) else { throw Failure.missing("Exact discovery address") }
            try service.requireIdle()
        }

        // Merely showing or declining the approval must not open a socket.
        try reviewRequest()
        try captureSheet("31-loopback-discovery-approval", button: "agent.connectionConfirm", app)
        try click("agent.connectionCancel", app)
        XCTAssertTrue(preview.waitForNonExistence(timeout: 8))
        try service.requireIdle()

        // Hold the first approved GET open while cancelling from the sheet.
        // A stale request must not choose a model or satisfy the next approval.
        try reviewRequest()
        try click("agent.connectionConfirm", app)
        try service.withVerifiedGET { _ in
            try click("agent.connectionCancel", app)
            XCTAssertTrue(preview.waitForNonExistence(timeout: 8))
        }
        XCTAssertTrue((model.value as? String ?? "").isEmpty)
        XCTAssertEqual(endpoint.value as? String, service.root)
        XCTAssertFalse(candidate("agent.useModel", app).exists)

        try reviewRequest()
        try click("agent.connectionConfirm", app)
        try service.withVerifiedGET { try service.respond(to: $0) }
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
        try service.requireIdle()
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

/// The XCTest runner and the signed app are separate processes. Keep the
/// socket synchronous here so each UI approval controls exactly one response.
private struct DiscoveryFixture {
    private enum Failure: Error { case socket, unexpectedConnection, timeout, method, host, credentials, body, reply }
    private let listener: Int32
    private let host: String
    let selection: String
    var models: [String] { ["synthetic-draft", selection] }
    var root: String { "http://\(host)/v1" }

    init() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.socket }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        guard bound, address.sin_addr.s_addr == inet_addr("127.0.0.1"), listen(fd, 2) == 0 else {
            Darwin.close(fd)
            throw Failure.socket
        }
        let port = UInt16(bigEndian: address.sin_port)
        listener = fd
        host = "127.0.0.1:\(port)"
        selection = "synthetic-reader-\(port)"
    }

    func close() { Darwin.close(listener) }

    private func ready(_ socket: Int32, milliseconds: Int32) throws -> Bool {
        var item = pollfd(fd: socket, events: Int16(POLLIN), revents: 0)
        let result = poll(&item, 1, milliseconds)
        guard result >= 0 else { throw Failure.socket }
        return result > 0
    }

    func requireIdle() throws {
        if try ready(listener, milliseconds: 0) { throw Failure.unexpectedConnection }
    }

    func withVerifiedGET(_ respond: (Int32) throws -> Void) throws {
        guard try ready(listener, milliseconds: 15_000) else { throw Failure.timeout }
        let client = Darwin.accept(listener, nil, nil)
        guard client >= 0 else { throw Failure.socket }
        defer { Darwin.close(client) }
        var noPipe: Int32 = 1
        guard setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noPipe, socklen_t(MemoryLayout<Int32>.size)) == 0
        else { throw Failure.socket }
        var bytes = Data()
        let end = Data("\r\n\r\n".utf8)
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while bytes.range(of: end) == nil {
            guard bytes.count < 16_384, ContinuousClock.now < deadline,
                  try ready(client, milliseconds: 4_000) else { throw Failure.timeout }
            let size = Darwin.recv(client, &buffer, 4_096, 0)
            guard size > 0 else { throw Failure.socket }
            bytes.append(contentsOf: buffer.prefix(size))
        }
        guard let boundary = bytes.range(of: end), boundary.upperBound == bytes.endIndex
        else { throw Failure.body }
        // Only report failure categories to XCTest. Never attach raw request bytes.
        let header = String(decoding: bytes[..<boundary.lowerBound], as: UTF8.self)
        let forbidden = ["Synthetic Reader", "Evidence reviewer", "Report the trial period", "lifeos://"]
        guard !forbidden.contains(where: header.contains) else { throw Failure.body }
        let lines = header.components(separatedBy: "\r\n")
        guard lines.first == "GET /v1/models HTTP/1.1" else { throw Failure.method }
        var hosts = [String]()
        for line in lines.dropFirst() {
            let pair = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { throw Failure.body }
            let value = pair[1].trimmingCharacters(in: .whitespaces)
            switch pair[0].lowercased() {
            case "host": hosts.append(value)
            case "authorization", "proxy-authorization", "cookie", "x-api-key": throw Failure.credentials
            case "transfer-encoding", "idempotency-key": throw Failure.body
            case "content-length": guard value == "0" else { throw Failure.body }
            default: break
            }
        }
        guard hosts == [host] else { throw Failure.host }
        try respond(client)
    }

    func respond(to client: Int32) throws {
        let payload = try JSONSerialization.data(withJSONObject: ["data": models.map { ["id": $0] }])
        let header = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n"
        let data = Data(header.utf8) + payload
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { throw Failure.reply }
            var offset = 0
            while offset < raw.count {
                let sent = Darwin.send(client, base.advanced(by: offset), raw.count - offset, 0)
                guard sent > 0 else { throw Failure.reply }
                offset += sent
            }
        }
    }
}
