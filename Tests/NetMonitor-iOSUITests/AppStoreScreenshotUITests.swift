import XCTest

final class AppStoreScreenshotUITests: IOSUITestCase {
    /// Without these, opening the Map would scan this network and the dashboard would look up its public address.
    override var additionalLaunchEnvironment: [String: String] { ["UITEST_FAKE_DEVICES": "1", "UITEST_FAKE_ISP": "1"] }

    private lazy var outputDirectory: URL = {
        let env = ProcessInfo.processInfo.environment
        let path = env["APPSTORE_SCREENSHOT_DIR"] ?? "/tmp/netmonitor-appstore-screenshots"
        return URL(fileURLWithPath: path, isDirectory: true)
    }()

    func testCaptureAppStoreScreenshots() throws {
        try prepareOutputDirectory()

        // 1) Dashboard
        XCTAssertTrue(ui("screen_dashboard").waitForExistence(timeout: 10))
        capture("01-dashboard")

        // 2) Network Map
        openTab("Map", expectedScreen: "screen_networkMap")
        capture("02-network-map")

        // 3) Tools Hub
        openTab("Tools", expectedScreen: "screen_tools")
        capture("03-tools")

        // 4) Traceroute
        captureToolScreen(
            toolCardIdentifier: "tools_card_traceroute",
            expectedScreenIdentifier: "screen_tracerouteTool",
            fileName: "04-traceroute"
        )

        // 5) Speed Test
        captureToolScreen(
            toolCardIdentifier: "quickAction_button_speedTest",
            expectedScreenIdentifier: "screen_speedTestTool",
            fileName: "05-speed-test"
        )

        // 6) World Ping
        captureToolScreen(
            toolCardIdentifier: "tools_card_world_ping",
            expectedScreenIdentifier: "screen_worldPingTool",
            fileName: "06-world-ping"
        )

        // 7) Ping
        captureToolScreen(
            toolCardIdentifier: "tools_card_ping",
            expectedScreenIdentifier: "screen_pingTool",
            fileName: "07-ping"
        )

        // 8) Web Browser
        captureToolScreen(
            toolCardIdentifier: "tools_card_web_browser",
            expectedScreenIdentifier: "screen_webBrowser",
            fileName: "08-web-browser"
        )

        // 9) Timeline
        openTab("Timeline", expectedScreen: "screen_networkTimeline")
        capture("09-timeline")

        // 10) Settings
        openTab("Dashboard", expectedScreen: "screen_dashboard")
        let settingsButton = app.buttons["dashboard_button_settings"]
        requireExists(settingsButton, timeout: 5, message: "Expected Settings button on Dashboard")
        settingsButton.tap()
        XCTAssertTrue(ui("screen_settings").waitForExistence(timeout: 5))
        pauseForAnimation()
        capture("10-settings")
    }

    // MARK: - Helpers

    private func prepareOutputDirectory() throws {
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        // An older run's picture of Geo Trace, which the app no longer offers (#1083).
        try? FileManager.default.removeItem(at: outputDirectory.appendingPathComponent("04-geo-trace.png"))
    }

    private func openTab(_ tabName: String, expectedScreen: String) {
        let tab = app.tabBars.buttons[tabName]
        requireExists(tab, timeout: 5, message: "Expected tab \(tabName)")
        tab.tap()
        XCTAssertTrue(
            ui(expectedScreen).waitForExistence(timeout: 8),
            "Expected screen \(expectedScreen) after selecting \(tabName)"
        )
        pauseForAnimation()
    }

    private func captureToolScreen(
        toolCardIdentifier: String,
        expectedScreenIdentifier: String,
        fileName: String
    ) {
        if toolCardIdentifier.hasPrefix("tools_card_") {
            openTool(card: toolCardIdentifier, screen: expectedScreenIdentifier)
        } else {
            openTab("Tools", expectedScreen: "screen_tools")
            requireExists(app.buttons[toolCardIdentifier], timeout: 3, message: "Expected \(toolCardIdentifier)").tap()
            XCTAssertTrue(
                ui(expectedScreenIdentifier).waitForExistence(timeout: 8),
                "Expected screen \(expectedScreenIdentifier)"
            )
        }
        pauseForAnimation()
        capture(fileName)
        navigateBackFromTool()
    }

    private func navigateBackFromTool() {
        let backButton = app.navigationBars.buttons.firstMatch
        requireExists(backButton, timeout: 5, message: "Expected navigation back button")
        backButton.tap()
        XCTAssertTrue(ui("screen_tools").waitForExistence(timeout: 8))
        pauseForAnimation()
    }

    private func pauseForAnimation() {
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
    }

    private func capture(_ name: String) {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)

        let fileURL = outputDirectory.appendingPathComponent("\(name).png")
        do {
            try screenshot.pngRepresentation.write(to: fileURL)
        } catch {
            XCTFail("Failed to save screenshot \(name): \(error)")
        }
    }

    private func ui(_ identifier: String) -> XCUIElement {
        app.byID(identifier)
    }
}
