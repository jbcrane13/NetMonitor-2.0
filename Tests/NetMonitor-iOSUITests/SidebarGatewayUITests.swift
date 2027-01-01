import XCTest

/// #1179: the iPad sidebar's gateway time. Only the Dashboard refreshes it.
@MainActor
final class SidebarGatewayUITests: IOSUITestCase {
    override var additionalLaunchArguments: [String] { ["-autoRefreshInterval", "<integer>0</integer>"] } // Manual
    override func setUp() async throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "The sidebar is the iPad's")
        XCUIDevice.shared.orientation = .landscapeLeft
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        try await super.setUp()
    }

    private func sidebarShows(_ time: String, _ message: String) {
        requireExists(app.text(carrying: "sidebar_label_gatewayLatency", matching: time), timeout: 20, message: message)
    }

    func testTheSidebarShowsTheGatewayTimeOnlyOnTheDashboard() {
        sidebarShows("73ms", "The Dashboard's gateway time")
        attachPicture(of: app.collectionViews.firstMatch, named: "1179-dashboard")
        requireExists(app.byID("contentView_tab_tools").firstMatch, message: "Tools in the sidebar").tap()
        sidebarShows("—", "No time where nothing refreshes it")
        attachPicture(of: app.collectionViews.firstMatch, named: "1179-tools")
        requireExists(app.byID("contentView_tab_dashboard").firstMatch, message: "Dashboard in the sidebar").tap()
        sidebarShows("73ms", "The time again")
        requireExists(app.byID("dashboard_button_settings"), message: "Settings").tap()
        sidebarShows("—", "Settings covers the Dashboard")
    }

    func testAGuessedGatewayHasNoTimeInTheSidebar() throws {
        app.terminate()
        app.launchEnvironment["UITEST_GATEWAY"] = "guessed-answers"
        try app.launchWithFixtureDevices()
        sidebarShows("—", "A guess's reply time is not the router's")
        attachPicture(of: app.collectionViews.firstMatch, named: "1179-guessed")
    }

    private func sidebar(_ label: String, shows text: String) -> XCUIElement {
        app.text(carrying: "sidebar_label_\(label)", matching: text)
    }

    /// #1125: a move to another network while a page other than the Dashboard is open.
    func testTheSidebarFollowsAMoveMadeWhileToolsIsOpen() throws {
        app.terminate()
        app.launchEnvironment["UITEST_NETWORK_MOVE"] = "1"
        try app.launchWithFixtureDevices()
        requireExists(sidebar("networkName", shows: "Example Wi-Fi A"), timeout: 20, message: "The first network")
        requireExists(sidebar("deviceCount", shows: "5"), timeout: 20, message: "With its devices")
        // Not the Map: it shows the test Mac's real network.
        requireExists(app.byID("contentView_tab_tools").firstMatch, message: "Tools in the sidebar").tap()
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10), "In the background")
        app.activate()
        requireExists(sidebar("networkName", shows: "Example Wi-Fi B"), timeout: 20, message: "The new network's name")
        XCTAssertTrue(app.byID("sidebar_label_deviceCount").waitForNonExistence(timeout: 10), "The new network has no devices")
        attachPicture(of: app.collectionViews.firstMatch, named: "1125-moved")
    }
}
