import XCTest

final class NativeControlsTests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func launchApp() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-ContextPortHTTPSStreamFixture", "YES",
                                "-device.commandWatcherDisabled", "NO",
                                "-device.autoStart", "NO",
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

    func testSharedFolderPickerDoesNotRequireProtectedReader() {
        let app = launchApp()
        let server = app.buttons["contextPortConnectTest"]
        XCTAssertTrue(server.waitForExistence(timeout: 20), "Server ribbon control missing")
        server.tap()
        XCTAssertTrue(app.navigationBars["ContextPort Workspace"].waitForExistence(timeout: 15))
        for title in ["All server tools & packages", "Device Permissions", "Choose device folder"] {
            let link = app.buttons[title]
            for _ in 0..<14 {
                if link.exists && link.isHittable { break }
                app.swipeUp(velocity: .slow)
            }
            XCTAssertTrue(link.exists && link.isHittable, "Cannot reach \(title)")
            link.tap()
        }
        XCTAssertTrue(app.staticTexts["sharedFolderName"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["chooseNativeSharedFolder"].exists)
    }

    func testDevicePanelOpensClosesAndReopens() {
        let app = launchApp()
        let connect = app.buttons["contextPortConnectTest"]
        for _ in 0..<2 {
            XCTAssertTrue(connect.waitForExistence(timeout: 20), "Device ribbon control missing")
            connect.tap()
            let done = app.buttons["contextPortConnectDone"]
            XCTAssertTrue(done.waitForExistence(timeout: 10), "Device panel did not open")
            XCTAssertTrue(app.navigationBars["ContextPort Workspace"].exists, "Workspace is not the server landing page")
            XCTAssertTrue(app.staticTexts["commandMonitorState"].waitForExistence(timeout: 10),
                          "Monitor status unavailable")
            done.tap()
            XCTAssertTrue(connect.waitForExistence(timeout: 10), "Ribbon not restored")
        }
    }

    func testBundledRuntimeExecutesCommandsWithoutExternalDependencies() {
        let app = launchApp()
        let connect = app.buttons["contextPortConnectTest"]
        XCTAssertTrue(connect.waitForExistence(timeout: 20), "Connect & Test ribbon missing")
        connect.tap()
        let diagnostics = app.buttons["contextPortConnectionDiagnostics"]
        for _ in 0..<8 {
            if diagnostics.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(diagnostics.isHittable, "Connection & Diagnostics navigation missing")
        diagnostics.tap()
        let result = app.staticTexts["runtimeCheckResult"]
        XCTAssertTrue(result.waitForExistence(timeout: 90), "Bundled runtime check did not complete")
        let diagnostic = result.label
        XCTAssertTrue(diagnostic.contains("Native executor: passed"), diagnostic)
        XCTAssertTrue(diagnostic.contains("Bundled Python: passed"), diagnostic)
        XCTAssertTrue(diagnostic.contains("Embedded MCP: passed"), diagnostic)
    }

    private func assertRecoveredChat(_ app: XCUIApplication, showing reply: String,
                                     timeout: TimeInterval = 35, file: StaticString = #filePath, line: UInt = #line) {
        guard app.staticTexts[reply].waitForExistence(timeout: timeout) else {
            let failure = app.staticTexts["chatRefreshFailure"]
            let reason = failure.exists ? failure.label : "No response became visible before the deadline"
            XCTFail("Missing '\(reply)' during recovery. \(reason)", file: file, line: line)
            return
        }
        let committed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"),
                                                  object: app.buttons["cancelChatRefresh"])
        XCTAssertEqual(XCTWaiter.wait(for: [committed], timeout: 5), .completed,
                       "A reply was exposed before the refresh completed", file: file, line: line)
        XCTAssertTrue(app.staticTexts[reply].exists, "The replacement was discarded", file: file, line: line)
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "Message").count, 1,
                       "Expected one accessible composer after refresh", file: file, line: line)
    }

    func testChatFooterReturnsAfterKeyboardDismissalAndSettings() {
        let app = XCUIApplication()
        app.launchArguments += ["-ContextPortViewportFixture", UUID().uuidString,
                                "-ContextPortForceContainerFree", "YES",
                                "-MultiAIActiveProviderID", "chatgpt",
                                "-device.autoStart", "NO",
                                "-device.commandWatcherDisabled", "YES",
                                "-ProgressiveChatAccessEnabled", "NO",
                                "-ChatGPTMobileWebFallbackEnabled", "NO",
                                "-StartChatGPTChatsAsTemporary", "NO",
                                "-CheckForUpdatesOnStart", "NO",
                                "-restoreLastChatEnabled", "NO"]
        app.launch()
        let editor = app.textViews["Message"]
        XCTAssertTrue(editor.waitForExistence(timeout: 30), "Missing chat footer")
        let initialY = editor.frame.midY
        let settings = app.buttons["contextPortSettings"]
        XCTAssertGreaterThan(initialY, app.frame.height * 0.7)
        editor.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "Software keyboard did not open")
        editor.typeText("Test")
        XCTAssertLessThan(editor.frame.midY, initialY - 100, "The keyboard covered the message field")
        app.buttons["Send"].tap()
        XCTAssertTrue(app.staticTexts["Accepted, reply pending"].waitForExistence(timeout: 10))
        XCTAssertTrue(settings.isHittable)
        settings.tap()
        let done = app.buttons["contextPortSettingsDone"]
        XCTAssertTrue(done.waitForExistence(timeout: 15))
        done.tap()

        assertRecoveredChat(app, showing: "Saved response visible")
        XCTAssertTrue(app.staticTexts["Original POST count: 1"].exists, "Sent the same message twice")
        XCTAssertTrue(app.staticTexts["Refresh GET count: 2"].exists, "Did not re-read the pending reply")
        XCTAssertTrue(editor.isHittable)
        XCTAssertEqual(editor.frame.midY, initialY, accuracy: 24, "Footer failed to return to full height")
        app.buttons["Open menu"].tap()
        app.buttons["Close menu"].tap()
        editor.tap()
        editor.typeText("Follow up")
        app.buttons["Send"].tap()
        XCTAssertTrue(app.staticTexts["Reply received for Follow up"].waitForExistence(timeout: 15))
        XCTAssertEqual(editor.frame.midY, initialY, accuracy: 24, "Normal send left a keyboard-sized gap")
        XCTAssertTrue(editor.isHittable)
        XCTAssertTrue(settings.isHittable)
    }

    func testFailedReplyModuleRecoversInTheSameConversation() {
        let app = XCUIApplication()
        app.launchArguments += ["-ContextPortModuleFixture", UUID().uuidString,
                                "-ContextPortForceContainerFree", "YES",
                                "-MultiAIActiveProviderID", "chatgpt", "-device.autoStart", "NO",
                                "-CheckForUpdatesOnStart", "NO", "-restoreLastChatEnabled", "NO"]
        app.launch()
        let editor = app.textFields["Message"]
        XCTAssertTrue(editor.waitForExistence(timeout: 25))
        editor.tap()
        editor.typeText("Load modules")
        app.buttons["Send"].tap()
        XCTAssertTrue(app.staticTexts["Reply script unavailable"].waitForExistence(timeout: 12),
                      "The HTTPS fixture did not exercise the failed script")
        assertRecoveredChat(app, showing: "Saved module reply")
        XCTAssertTrue(app.staticTexts["Original POST count: 1"].exists, "Replayed the accepted message")
        XCTAssertTrue(app.staticTexts["Refresh GET count: 1"].exists, "The cache refill was late")
        app.buttons["Open menu"].tap()
        XCTAssertTrue(app.buttons["Close menu"].waitForExistence(timeout: 5))
        XCTAssertTrue(editor.isHittable && app.buttons["contextPortSettings"].isHittable)
    }

    func testContainerlessChatReceivesRealHTTPSStream() {
        let app = XCUIApplication()
        app.launchArguments += ["-ContextPortHTTPSStreamFixture",
                                "-ContextPortForceContainerFree", "YES",
                                "-MultiAIActiveProviderID", "chatgpt",
                                "-device.autoStart", "NO",
                                "-device.commandWatcherDisabled", "YES",
                                "-CheckForUpdatesOnStart", "NO",
                                "-restoreLastChatEnabled", "NO",
                                "-developerModeEnabled", "NO"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Storage mode: containerless"].waitForExistence(timeout: 30),
                      "Containerless HTTPS page did not load")
        XCTAssertTrue(app.staticTexts["HTTPS secure context"].exists,
                      "WebKit did not establish a secure context")
        let message = app.textFields["Message"]
        XCTAssertTrue(message.waitForExistence(timeout: 10))
        message.tap()
        message.typeText("CI message")
        let send = app.buttons["Send test message"]
        XCTAssertTrue(send.waitForExistence(timeout: 10))
        send.tap()
        XCTAssertTrue(app.staticTexts["Network echo: CI message"].waitForExistence(timeout: 15),
                      "The HTTPS server did not return the submitted message")
        XCTAssertTrue(app.staticTexts["Network second chunk."].waitForExistence(timeout: 15),
                      "The second network chunk did not arrive")
        XCTAssertTrue(app.staticTexts["Network reply complete"].waitForExistence(timeout: 15),
                      "The HTTPS stream did not complete")
        let settings = app.buttons["contextPortSettings"]
        XCTAssertTrue(settings.isHittable, "Native controls stopped responding")
        settings.tap()
        XCTAssertTrue(app.buttons["contextPortSettingsDone"].waitForExistence(timeout: 10))
    }

    func testPrimaryChatSendsAndRendersStreamedReplyInContainerlessMode() {
        let app = XCUIApplication()
        app.launchArguments += ["-ContextPortChatReplyRegressionFixture", "YES",
                                "-ContextPortForceContainerFree", "YES",
                                "-MultiAIActiveProviderID", "chatgpt",
                                "-device.autoStart", "NO",
                                "-device.commandWatcherDisabled", "YES",
                                "-CheckForUpdatesOnStart", "NO",
                                "-restoreLastChatEnabled", "NO",
                                "-developerModeEnabled", "NO"]
        app.launch()

        XCTAssertTrue(app.staticTexts["Storage mode: containerless"].waitForExistence(timeout: 20),
                      "Primary profile page did not report containerless mode")
        XCTAssertTrue(app.staticTexts["WebKit store: persistent"].exists,
                      "Primary ChatGPT did not use its persistent WebKit store")

        XCTAssertTrue(app.staticTexts["Primary session restore: WebKit only"].exists,
                      "Primary ChatGPT must not reapply saved cookie or localStorage snapshots")

        let message = app.textFields["Message"]
        XCTAssertTrue(message.waitForExistence(timeout: 10), "Chat composer is missing")
        message.tap()
        message.typeText("CI message")

        let send = app.buttons["Send test message"]
        XCTAssertTrue(send.waitForExistence(timeout: 10), "Send control is missing")
        send.tap()

        XCTAssertTrue(app.staticTexts["User sent: CI message"].waitForExistence(timeout: 10),
                      "The message was not submitted")
        XCTAssertTrue(app.staticTexts["Network echo: CI message"].waitForExistence(timeout: 10),
                      "The first streamed response chunk did not arrive")
        XCTAssertTrue(app.staticTexts["Network second chunk."].waitForExistence(timeout: 10),
                      "The second streamed response chunk did not arrive")
        XCTAssertTrue(app.staticTexts["Network reply complete"].waitForExistence(timeout: 10),
                      "The response stream did not complete")

        let settings = app.buttons["contextPortSettings"]
        XCTAssertTrue(settings.isHittable, "Native app controls stopped responding after the reply")
        settings.tap()
        XCTAssertTrue(app.buttons["contextPortSettingsDone"].waitForExistence(timeout: 10),
                      "Native Settings did not open after the streamed reply")
    }

    private func openStalledRoute() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-ContextPortRouteFixture", UUID().uuidString,
                                "-ContextPortForceContainerFree", "YES",
                                "-MultiAIActiveProviderID", "chatgpt",
                                "-device.autoStart", "NO",
                                "-device.commandWatcherDisabled", "NO",
                                "-CheckForUpdatesOnStart", "NO",
                                "-restoreLastChatEnabled", "NO"]
        app.launch()
        XCTAssertTrue(app.buttons["Open chats"].waitForExistence(timeout: 25))
        app.buttons["Open chats"].tap()
        app.buttons["Saved conversation"].tap()
        XCTAssertTrue(app.staticTexts["Conversation pending"].waitForExistence(timeout: 5))
        return app
    }

    func testSavedRouteRecoversAndAcceptsRepeatedInput() {
        let app = openStalledRoute()
        assertRecoveredChat(app, showing: "Saved answer rendered", timeout: 38)
        app.buttons["Open menu"].tap()
        app.buttons["Close menu"].tap()
        XCTAssertTrue(app.buttons["Open menu"].exists)
        let editor = app.textFields["Message"]
        editor.tap()
        editor.typeText("After recovery")
        app.buttons["Send test message"].tap()
        XCTAssertTrue(app.staticTexts["Network echo: After recovery"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Network reply complete"].waitForExistence(timeout: 10))
    }

    func testStalledRoutePreservesUnsentDraft() {
        let app = openStalledRoute()
        let editor = app.textFields["Message"]
        editor.tap()
        editor.typeText("Keep this draft")
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 10))
        app.buttons["contextPortSettings"].tap()
        let done = app.buttons["contextPortSettingsDone"]
        XCTAssertTrue(done.waitForExistence(timeout: 10))
        done.tap()
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        XCTAssertEqual(editor.value as? String, "Keep this draft")
        app.buttons["Finish editing"].tap()
        let dismissed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: keyboard)
        XCTAssertEqual(XCTWaiter.wait(for: [dismissed], timeout: 8), .completed)
        // A draft protects the page even after the software keyboard is gone.
        XCTAssertFalse(app.staticTexts["Saved answer rendered"].waitForExistence(timeout: 14))
        XCTAssertEqual(editor.value as? String, "Keep this draft")
        XCTAssertTrue(app.staticTexts["Conversation pending"].exists)
        app.buttons["Discard draft"].tap()
        assertRecoveredChat(app, showing: "Saved answer rendered", timeout: 38)
        XCTAssertTrue(editor.isHittable, "The keyboard left recovery paused after the draft was discarded")
    }

    private func refreshStalledChat(_ prompt: String, manual: Bool = true) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += ["-ContextPortRecoveryFixture", UUID().uuidString,
                                "-ContextPortForceContainerFree", "YES",
                                "-MultiAIActiveProviderID", "chatgpt",
                                "-device.autoStart", "NO",
                                "-device.commandWatcherDisabled", "YES",
                                "-CheckForUpdatesOnStart", "NO",
                                "-restoreLastChatEnabled", "NO"]
        app.launch()
        let editor = app.textFields["Message"]
        XCTAssertTrue(editor.waitForExistence(timeout: 25), "Recovery fixture did not load")
        editor.tap()
        editor.typeText(prompt)
        app.buttons["Send test message"].tap()
        XCTAssertTrue(app.staticTexts["Message accepted, waiting for reply"].waitForExistence(timeout: 10),
                      "Server did not accept the original message")
        guard manual else { return app }
        let actions = app.buttons["contextPortChatActions"]
        XCTAssertTrue(actions.waitForExistence(timeout: 8))
        actions.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let refresh = app.buttons["Refresh"]
        XCTAssertTrue(refresh.waitForExistence(timeout: 8), "Refresh menu item missing")
        refresh.tap()
        return app
    }

    func testSavedReplyCanRecoverWithoutManualRefresh() {
        let app = refreshStalledChat("Lost stream", manual: false)
        assertRecoveredChat(app, showing: "Restored reply: Lost stream", timeout: 60)
        XCTAssertTrue(app.staticTexts["Original POST count: 1"].exists)
    }

    func testCancellingRefreshKeepsThePendingChatInteractive() {
        let app = refreshStalledChat("Stale reply")
        let cancel = app.buttons["cancelChatRefresh"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 10))
        // Both documents have an editor now. Only the original is usable.
        XCTAssertTrue(app.staticTexts["Waiting for the latest reply…"].waitForExistence(timeout: 18))
        XCTAssertEqual(app.textFields.matching(identifier: "Message").count, 1)
        XCTAssertTrue(app.textFields["Message"].isHittable)
        XCTAssertFalse(app.staticTexts["Restored reply: Stale reply"].exists)
        cancel.tap()
        XCTAssertTrue(app.staticTexts["User sent: Stale reply"].exists)
        let editor = app.textFields["Message"]
        editor.tap()
        editor.typeText("Still here")
        XCTAssertEqual(editor.value as? String, "Still here")
        XCTAssertFalse(cancel.exists)
    }

    func testOlderReplyCannotReplacePendingTurn() {
        let app = refreshStalledChat("Stale reply")
        let failure = app.staticTexts["chatRefreshFailure"]
        XCTAssertTrue(failure.waitForExistence(timeout: 35))
        XCTAssertTrue(failure.label.contains("latest reply has not finished"))
        XCTAssertTrue(app.staticTexts["User sent: Stale reply"].exists)
        XCTAssertFalse(app.staticTexts["Restored reply: Stale reply"].exists)
    }

    func testRefreshRecoversBlankPageWithoutRepostingStalledMessage() {
        let app = refreshStalledChat("Recover me")
        assertRecoveredChat(app, showing: "Restored reply: Recover me")
        XCTAssertTrue(app.staticTexts["Original POST count: 1"].exists, "Refresh replayed the message")
        XCTAssertTrue(app.staticTexts["Refresh GET count: 2"].exists, "Expected one retry of the blank document")
        let editor = app.textFields["Message"]
        XCTAssertTrue(editor.isHittable, "Restored composer is not interactive")
        editor.tap()
        editor.typeText("Follow up")
        app.buttons["Send test message"].tap()
        XCTAssertTrue(app.staticTexts["Network echo: Follow up"].waitForExistence(timeout: 12))
        XCTAssertTrue(app.staticTexts["Network reply complete"].waitForExistence(timeout: 12),
                      "New replies failed to stream after refresh")
    }

    func testFailedRefreshRetainsOriginalPageAndReportsHTTPStatus() {
        let app = refreshStalledChat("Fail refresh")
        let failure = app.staticTexts["chatRefreshFailure"]
        XCTAssertTrue(failure.waitForExistence(timeout: 35), "Missing native refresh failure")
        XCTAssertTrue(failure.label.contains("HTTP 503"), "Unexpected refresh failure: \(failure.label)")
        XCTAssertTrue(app.staticTexts["User sent: Fail refresh"].exists, "Refresh discarded the chat")
        XCTAssertTrue(app.staticTexts["Message accepted, waiting for reply"].exists)
    }

    private func closeLinkBrowser(in app: XCUIApplication, after link: String) {
        let done = app.buttons["Done"]
        let ready = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND enabled == true AND hittable == true"),
            object: done)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 20), .completed,
                       "Safari's Done button never became tappable after \(link)")
        // On the iOS 18 simulator, tap() targeted the corner of the remote Safari button.
        XCTAssertTrue(app.frame.contains(done.frame), "Safari's Done button is off screen")
        done.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"),
                                              object: done)
        XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 10), .completed,
                       "Safari stayed open after tapping Done for \(link)")
    }

    func testExternalWebLinksOpenAndReturnToChat() {
        let app = XCUIApplication()
        app.launchArguments += ["-ContextPortLinkRegressionFixture", "YES",
                                "-MultiAIActiveProviderID", "chatgpt", "-device.autoStart", "NO",
                                "-CheckForUpdatesOnStart", "NO", "-developerModeEnabled", "NO"]
        app.launch()
        let ordinary = app.links["Ordinary external link"]
        XCTAssertTrue(ordinary.waitForExistence(timeout: 25), "Local HTTPS link fixture did not load")
        ordinary.tap()
        closeLinkBrowser(in: app, after: "ordinary link")
        XCTAssertTrue(ordinary.waitForExistence(timeout: 10) && ordinary.isHittable,
                      "Chat link unavailable after Safari closed")
        XCTAssertTrue(app.staticTexts["Links tapped: 1"].waitForExistence(timeout: 5),
                      "Ordinary link did not preserve the original document")
        let popup = app.links["New window link"]
        XCTAssertTrue(popup.waitForExistence(timeout: 10), "New-window fixture missing")
        popup.tap()
        let confirmation = app.alerts["Open external link?"]
        if confirmation.waitForExistence(timeout: 3) {
            confirmation.buttons["Open Link"].tap()
        }
        closeLinkBrowser(in: app, after: "new-window link")
        XCTAssertTrue(app.staticTexts["Links tapped: 2"].waitForExistence(timeout: 10),
                      "New-window link did not preserve the original document")
        let scripted = app.buttons["Scripted external link"]
        XCTAssertTrue(scripted.waitForExistence(timeout: 10), "Chat was not retained after popup")
        scripted.tap()
        XCTAssertTrue(confirmation.waitForExistence(timeout: 15), "Scripted link was silently discarded or launched without approval")
        confirmation.buttons["Cancel"].tap()
        XCTAssertTrue(scripted.waitForExistence(timeout: 10) && scripted.isHittable,
                      "Chat unavailable after cancelling the scripted link")
        XCTAssertTrue(app.staticTexts["Links tapped: 3"].waitForExistence(timeout: 5),
                      "Cancellation did not preserve the original document")
    }

    func testScanActionDisplaysStatusAndSettingsStillOpens() {
        let app = launchApp()
        let actions = app.buttons["contextPortChatActions"]
        XCTAssertTrue(actions.waitForExistence(timeout: 20), "Chat action menu missing")
        // Tap the center of the visible native ribbon. XCUIElement.tap() attempted
        // an unsupported scroll-to-visible action on this fixed SwiftUI menu.
        XCTAssertTrue(actions.isEnabled && app.frame.contains(actions.frame), "Chat actions outside the app")
        actions.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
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
