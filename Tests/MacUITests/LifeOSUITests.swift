import XCTest

/// Runs against the packaged app in an isolated macOS account. No database access or test-only routes.
final class LifeOSUITests: XCTestCase {
    @MainActor
    func testEvidenceReview() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 30))
        app.activate()
        try requireForeground(app, at: "launch")

        // Keep reruns isolated. A restored workspace gets a fresh example through the native library menu.
        let welcome = candidate("welcome.example", in: app)
        if welcome.waitForExistence(timeout: 6) {
            try capture(app, as: "01-welcome")
            try press(welcome, in: app, step: "welcome.example")
        } else {
            try click("library.switcher", in: app)
            let example = app.menuItems["Try a Separate Example"].firstMatch
            XCTAssertTrue(example.waitForExistence(timeout: 8))
            try press(example, in: app, step: "new example")
        }
        _ = try find("reader.title.claim", in: app)
        _ = try find("reference.open.waveform", in: app)
        _ = try find("reference.open.doc.richtext", in: app)
        try capture(app, as: "02-claim-and-sources")

        // The claim cites only the second of two identical sentences.
        try click("reference.open.waveform", in: app)
        try assertSecondClip(in: app)
        try capture(app, as: "03-second-audio-clip")
        try collect("waveform", in: app)
        try returnToClaim(in: app)

        _ = try find("reader.title.claim", in: app)
        try click("reference.open.doc.richtext", in: app)
        _ = try find("reader.title.pdf", in: app)
        let location = try find("reader.location", in: app)
        XCTAssertTrue(text(of: location).contains("Page 2"), "Incorrect PDF page: \(text(of: location))")
        let previous = try find("pdf.previous", in: app)
        XCTAssertTrue(previous.isEnabled)
        try capture(app, as: "04-pdf-region")
        try collect("doc.richtext", in: app)
        try returnToClaim(in: app)

        _ = try find("reader.title.claim", in: app)
        try collect("quote.bubble", in: app)
        try click("selection.review", in: app)
        try click("approval.preview", in: app)
        let input0 = try find("approval.input.0", in: app)
        let input1 = try find("approval.input.1", in: app)
        let input2 = try find("approval.input.2", in: app)
        XCTAssertTrue(text(of: input0).contains("先试两周"))
        XCTAssertTrue(text(of: input1).contains("周三晚复习"))
        XCTAssertTrue(text(of: input2).contains("长期"))
        XCTAssertFalse(candidate("approval.input.3", in: app).exists)
        let confirm = try find("approval.confirm", in: app)
        XCTAssertFalse(confirm.isEnabled)
        try click("approval.read", in: app)
        XCTAssertFalse(confirm.isEnabled)
        try click("approval.write", in: app)
        XCTAssertTrue(confirm.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        try capture(app, as: "05-review-scope")
        try press(confirm, in: app, step: "approval.confirm")
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 15))

        _ = try find("reader.title.artifact", in: app)
        let report = try find("reader.report", in: app)
        try capture(app, as: "06-cited-report")

        // The links inherit the read-only text's disabled AX flag on macOS 27.
        // Use the inline citation's own hit rectangle, never a window-relative position.
        try requireForeground(app, at: "inline citation")
        let citation = report.descendants(matching: .link)
            .matching(NSPredicate(format: "label == %@", "[1]")).firstMatch
        guard citation.waitForExistence(timeout: 10) else {
            try diagnose(app, at: "inline-citation")
            throw Failure.unavailable("First inline citation")
        }
        XCTAssertTrue(citation.identifier.hasPrefix("lifeos://library/"))
        XCTAssertTrue(citation.identifier.contains("fragment="))
        if citation.isEnabled {
            citation.click()
        } else {
            citation.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).click()
        }
        try assertSecondClip(in: app)
        try capture(app, as: "07-back-to-source")

        // The same ordered collection must also survive a fresh, independently approved group review.
        app.typeKey("r", modifierFlags: [.command, .option, .shift])
        _ = try find("batch.preview", in: app)
        try capture(app, as: "14-group-inputs")
        try click("batch.preview", in: app)
        let group = try find("batch.start", in: app)
        XCTAssertFalse(group.isEnabled)
        try click("batch.read", in: app)
        XCTAssertFalse(group.isEnabled)
        try click("batch.write", in: app)
        XCTAssertTrue(group.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        try capture(app, as: "15-group-approval")
        try press(group, in: app, step: "batch.start")
        _ = try find("batch.done", in: app)
        _ = try find("batch.result", in: app)
        XCTAssertEqual(app.descendants(matching: .button).matching(identifier: "batch.result").count, 2)
        try capture(app, as: "16-group-results")
        try click("batch.done", in: app)
        try assertSecondClip(in: app)
    }

    private enum Failure: Error {
        case appExited(String)
        case missingWindow(String)
        case unavailable(String)
    }

    @MainActor
    private func requireForeground(_ app: XCUIApplication, at step: String) throws {
        guard app.state == .runningForeground else {
            let log = XCTAttachment(string: "LifeOS left the foreground at \(step). State \(app.state.rawValue).")
            log.name = "Process state"
            log.lifetime = .keepAlways
            add(log)
            throw Failure.appExited(step)
        }
    }

    @MainActor
    private func candidate(_ id: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    @MainActor
    private func find(_ id: String, in app: XCUIApplication) throws -> XCUIElement {
        let element = candidate(id, in: app)
        for _ in 0..<8 {
            try requireForeground(app, at: id)
            if element.waitForExistence(timeout: 2) { return element }
            try requireForeground(app, at: id)
            // On macOS an accessibility group may expose the combined button label before the SF Symbol.
            let quote: String? = switch id {
            case "reference.open.waveform": "先试两周"
            case "reference.open.doc.richtext": "周三晚复习"
            default: nil
            }
            if let quote, !candidate("reader.title.artifact", in: app).exists {
                let button = app.buttons.matching(NSPredicate(format: "label CONTAINS %@ OR title CONTAINS %@",
                                                              quote, quote)).firstMatch
                if button.exists { return button }
            }
        }
        try diagnose(app, at: id)
        throw Failure.unavailable(id)
    }

    @MainActor
    private func diagnose(_ app: XCUIApplication, at step: String) throws {
        try requireForeground(app, at: step)
        guard app.windows.firstMatch.exists else { throw Failure.missingWindow(step) }
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = "Accessibility tree at \(step)"
        tree.lifetime = .keepAlways
        add(tree)
        try capture(app, as: "failure-\(step)")
    }

    @MainActor
    private func press(_ element: XCUIElement, in app: XCUIApplication, step: String) throws {
        try requireForeground(app, at: step)
        guard element.wait(for: \.isEnabled, toEqual: true, timeout: 6) else {
            try diagnose(app, at: step)
            throw Failure.unavailable(step)
        }
        try requireForeground(app, at: step)
        element.click()
    }

    @MainActor
    private func click(_ id: String, in app: XCUIApplication) throws {
        let first = try find(id, in: app)
        let element = app.descendants(matching: .any).matching(identifier: id)
            .allElementsBoundByIndex.first(where: { $0.isHittable }) ?? first
        try press(element, in: app, step: id)
    }

    @MainActor
    private func collect(_ symbol: String, in app: XCUIApplication) throws {
        try requireForeground(app, at: "collect \(symbol)")
        app.typeKey("k", modifierFlags: [.command, .shift])
        _ = try find("selection.entry.\(symbol)", in: app)
    }

    @MainActor
    private func returnToClaim(in app: XCUIApplication) throws {
        try requireForeground(app, at: "Back")
        app.typeKey("[", modifierFlags: .command)
        _ = try find("reader.title.claim", in: app)
        XCTAssertTrue(candidate("reader.location", in: app).waitForNonExistence(timeout: 5))
    }

    @MainActor
    private func assertSecondClip(in app: XCUIApplication) throws {
        _ = try find("reader.title.audio", in: app)
        let location = text(of: try find("reader.location", in: app))
        XCTAssertTrue(location.contains("1:15") && location.contains("1:20"), "Unexpected audio range \(location)")
        _ = try find("media.play", in: app)
    }

    @MainActor
    private func text(of item: XCUIElement) -> String {
        [item.label, item.title, item.value as? String ?? ""].joined(separator: " ")
    }

    @MainActor
    private func capture(_ app: XCUIApplication, as name: String) throws {
        try requireForeground(app, at: name)
        let window = app.windows.firstMatch
        guard window.exists else { throw Failure.missingWindow(name) }
        let image = XCTAttachment(screenshot: window.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }
}
