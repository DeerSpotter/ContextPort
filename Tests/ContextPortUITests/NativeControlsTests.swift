import XCTest

final class NativeControlsTests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func launchApp() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-device.autoStart", "NO",
                                "-CheckForUpdatesOnStart", "NO",
                                "-restoreLastChatEnabled", "NO",
                                "-developerModeEnabled", "NO"]
        app.launch()
        return app
    }

    func testSettingsOpensAndClosesRepeatedly() {
        let app = launchApp()
        let settings = app.buttons["contextPortSettings"]
        for _ in 0..<2 {
            XCTAssertTrue(settings.waitForExistence(timeout: 20), "Settings ribbon control missing")
            settings.tap()
            let done = app.buttons["contextPortSettingsDone"]
            XCTAssertTrue(done.waitForExistence(timeout: 10), "Native Settings route did not open")
            XCTAssertTrue(app.navigationBars["Settings"].exists, "Settings navigation bar missing")
            done.tap()
            XCTAssertTrue(settings.waitForExistence(timeout: 10), "Ribbon not restored after Settings")
        }
    }

    func testBundledRuntimeExecutesCommandsWithoutExternalDependencies() {
        let app = launchApp()
        let connect = app.buttons["contextPortConnectTest"]
        XCTAssertTrue(connect.waitForExistence(timeout: 20), "Connect & Test ribbon missing")
        connect.tap()
        let result = app.staticTexts["runtimeCheckResult"]
        XCTAssertTrue(result.waitForExistence(timeout: 90), "Bundled runtime check did not complete")
        let diagnostic = result.label
        XCTAssertTrue(diagnostic.contains("Native executor: passed"), diagnostic)
        XCTAssertTrue(diagnostic.contains("Bundled Python: passed"), diagnostic)
        XCTAssertTrue(diagnostic.contains("Embedded MCP: passed"), diagnostic)
    }

    func testScanActionDisplaysStatusAndSettingsStillOpens() {
        let app = launchApp()
        let actions = app.buttons["contextPortChatActions"]
        XCTAssertTrue(actions.waitForExistence(timeout: 20), "Chat action menu missing")
        actions.tap()
        let scan = app.buttons["Scan Last Command"]
        XCTAssertTrue(scan.waitForExistence(timeout: 8), "Scan Last Command menu item missing")
        scan.tap()
        let status = app.staticTexts["commandScanStatus"]
        XCTAssertTrue(status.waitForExistence(timeout: 20), "Scan tap did not produce visible progress or result")
        XCTAssertFalse(status.label.isEmpty, "Scan returned an empty status")
        let settings = app.buttons["contextPortSettings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 10), "Settings unavailable during scan")
        settings.tap()
        XCTAssertTrue(app.buttons["contextPortSettingsDone"].waitForExistence(timeout: 10),
                      "Settings could not open during or after a manual scan")
    }
}
