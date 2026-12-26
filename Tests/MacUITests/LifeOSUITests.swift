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

        // Keep reruns isolated. A restored workspace gets a fresh example through the native library menu.
        let welcome = candidate("welcome.example", in: app)
        if welcome.waitForExistence(timeout: 6) {
            capture(window, as: "01-welcome")
            welcome.click()
        } else {
            click("library.switcher", in: app)
            let example = app.menuItems["Try a Separate Example"].firstMatch
            XCTAssertTrue(example.waitForExistence(timeout: 8))
            example.click()
        }
        _ = find("reader.title.claim", in: app)
        _ = find("reference.open.waveform", in: app)
        _ = find("reference.open.doc.richtext", in: app)
        capture(window, as: "02-claim-and-sources")

        // The claim cites only the second of two identical sentences.
        click("reference.open.waveform", in: app)
        assertSecondClip(in: app)
        capture(window, as: "03-second-audio-clip")
        collect("waveform", in: app)
        app.typeKey("[", modifierFlags: .command)

        _ = find("reader.title.claim", in: app)
        click("reference.open.doc.richtext", in: app)
        _ = find("reader.title.pdf", in: app)
        let location = find("reader.location", in: app)
        XCTAssertTrue(text(of: location).contains("Page 2"), "Incorrect PDF page: \(text(of: location))")
        let previous = find("pdf.previous", in: app)
        XCTAssertTrue(previous.isEnabled)
        capture(window, as: "04-pdf-region")
        collect("doc.richtext", in: app)
        app.typeKey("[", modifierFlags: .command)

        _ = find("reader.title.claim", in: app)
        collect("quote.bubble", in: app)
        click("selection.review", in: app)
        click("approval.preview", in: app)
        let input0 = find("approval.input.0", in: app)
        let input1 = find("approval.input.1", in: app)
        let input2 = find("approval.input.2", in: app)
        XCTAssertTrue(text(of: input0).contains("先试两周"))
        XCTAssertTrue(text(of: input1).contains("周三晚复习"))
        XCTAssertTrue(text(of: input2).contains("长期"))
        XCTAssertFalse(candidate("approval.input.3", in: app).exists)
        let confirm = find("approval.confirm", in: app)
        XCTAssertFalse(confirm.isEnabled)
        click("approval.read", in: app)
        XCTAssertFalse(confirm.isEnabled)
        click("approval.write", in: app)
        XCTAssertTrue(confirm.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        capture(window, as: "05-review-scope")
        confirm.click()

        _ = find("reader.title.artifact", in: app)
        _ = find("reader.report", in: app)
        capture(window, as: "06-cited-report")

        // Follow the saved reference from the report after the new run has committed.
        click("reference.open.waveform", in: app)
        assertSecondClip(in: app)
        capture(window, as: "07-back-to-source")
    }

    @MainActor
    private func candidate(_ id: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    @MainActor
    private func find(_ id: String, in app: XCUIApplication, file: StaticString = #filePath,
                      line: UInt = #line) -> XCUIElement {
        let element = candidate(id, in: app)
        if !element.waitForExistence(timeout: 15) {
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = "Accessibility tree at \(id)"
            tree.lifetime = .keepAlways
            add(tree)
            capture(app.windows.firstMatch, as: "failure-\(id)")
            XCTFail("No accessible item with identifier \(id)", file: file, line: line)
        }
        return element
    }

    @MainActor
    private func click(_ id: String, in app: XCUIApplication) {
        let first = find(id, in: app)
        // The inspector and the reader can both expose the same evidence.
        let element = app.descendants(matching: .any).matching(identifier: id)
            .allElementsBoundByIndex.first(where: { $0.isHittable }) ?? first
        XCTAssertTrue(element.wait(for: \.isEnabled, toEqual: true, timeout: 8), id)
        element.click()
    }

    @MainActor
    private func collect(_ symbol: String, in app: XCUIApplication) {
        app.typeKey("k", modifierFlags: [.command, .shift])
        _ = find("selection.entry.\(symbol)", in: app)
    }

    @MainActor
    private func assertSecondClip(in app: XCUIApplication) {
        _ = find("reader.title.audio", in: app)
        let location = text(of: find("reader.location", in: app))
        XCTAssertTrue(location.contains("1:15") && location.contains("1:20"), "Unexpected audio range \(location)")
        _ = find("media.play", in: app)
    }

    @MainActor
    private func text(of item: XCUIElement) -> String {
        [item.label, item.title, item.value as? String ?? ""].joined(separator: " ")
    }

    @MainActor
    private func capture(_ window: XCUIElement, as name: String) {
        let image = XCTAttachment(screenshot: window.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }
}
