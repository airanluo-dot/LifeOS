import XCTest

final class NetworkIsolationUITests: XCTestCase {
    /// Only the bundled binary and its signed peer participate. No credentials
    /// are created or queried, and there is no request to a model or public site.
    @MainActor
    func testSignedServiceHandshake() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 30))
        app.activate()
        app.typeKey(",", modifierFlags: .command)
        let check = app.buttons["settings.checkService"].firstMatch
        XCTAssertTrue(check.waitForExistence(timeout: 12))
        check.click()
        let verified = app.descendants(matching: .any).matching(identifier: "settings.isolated").firstMatch
        XCTAssertTrue(verified.waitForExistence(timeout: 20))
        let window = app.windows.containing(.button, identifier: "settings.checkService").firstMatch
        if window.exists {
            let image = XCTAttachment(screenshot: window.screenshot())
            image.name = "30-network-isolation"
            image.lifetime = .keepAlways
            add(image)
        }
        app.typeKey("w", modifierFlags: .command)
    }
}
