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

    func testAGuessedGatewayHasNoTimeInTheSidebar() {
        app.terminate()
        app.launchEnvironment["UITEST_GATEWAY"] = "guessed-answers"
        app.launch()
        sidebarShows("—", "A guess's reply time is not the router's")
        attachPicture(of: app.collectionViews.firstMatch, named: "1179-guessed")
    }
}
