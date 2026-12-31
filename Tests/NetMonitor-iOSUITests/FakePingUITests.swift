import XCTest

/// #1026: the Dashboard, the Map, Ping Gateway and the Ping tool ping a stand-in in UI tests. With
/// `UITEST_FAKE_PING=1`, the default, every host answers in 73 ms and the gateway is 192.0.2.1. A real
/// gateway has another address, and nobody has a 192.0.2.x one (TEST-NET), so none of this shows with
/// real pings.
@MainActor
final class FakePingUITests: IOSUITestCase {
    private func openMap() {
        requireExists(app.tabBars.buttons["Map"], message: "The Map tab should exist").tap()
    }

    func testTheDashboardShowsTheStandInGateway() {
        requireExists(
            app.text(carrying: "dashboard_label_network", matching: "192\\.0\\.2\\.1"), timeout: 20,
            message: "The Dashboard's gateway should be the stand-in's"
        )
        captureScreenshot(named: "1026-dashboard-gateway")
    }

    func testTheDashboardShowsTheStandInInternetLatencies() {
        let card = app.byID("dashboard_card_anchorLatency")
        scrollToElement(card)
        let values = app.texts(carrying: "dashboard_card_anchorLatency").matching(NSPredicate(format: "label == '73'"))
        let all = XCTNSPredicateExpectation(predicate: NSPredicate(format: "count == 3"), object: values)
        XCTAssertEqual(XCTWaiter().wait(for: [all], timeout: 20), .completed, "Google, Cloudflare and Apple should all show 73")
        captureScreenshot(named: "1026-internet-latency")
    }

    /// 73 ms with nothing lost scores 81. A fast real network scores 100.
    func testTheHealthScoreUsesTheStandIn() {
        requireExists(
            app.text(carrying: "dashboard_card_healthScore", matching: "81"), timeout: 20,
            message: "The health score should be the stand-in's 81. 0 means the app had no network yet (#1095)"
        )
        captureScreenshot(named: "1026-health-score")
    }

    func testTheMapShowsTheStandInGateway() {
        openMap()
        requireExists(
            app.text(carrying: "networkMap_label_summary", matching: "192\\.0\\.2\\.1"), timeout: 20,
            message: "The Map's gateway should be the stand-in's"
        )
        requireExists(
            app.text(carrying: "networkMap_label_summary", matching: "Gateway: Reachable"), timeout: 5,
            message: "The Map should say the gateway answered"
        )
        captureScreenshot(named: "1026-map-gateway")
    }

    /// The sheet adds a network only when its gateway answers a ping.
    func testAddingANetworkPingsTheStandIn() {
        openAddNetworkSheetFromMap()
        // iOS 27 stamps the picker's id onto its segments, so find the segment by its label.
        let manualTab = app.buttons.matching(NSPredicate(format: "label == 'Manual'")).firstMatch
        requireExists(manualTab, message: "The sheet should offer a Manual tab").tap()
        clearAndTypeText("192.0.2.2", into: app.byID("addNetwork_textfield_gateway"))
        clearAndTypeText("192.0.2.0/24", into: app.byID("addNetwork_textfield_subnet"))
        clearAndTypeText("Example Office", into: app.byID("addNetwork_textfield_name"))
        requireExists(app.byID("networkSheet_button_addManual"), message: "The sheet should offer to add").tap()
        XCTAssertTrue(
            waitForDisappearance(app.navigationBars["Add Network"], timeout: 30), "192.0.2.2 should answer, so the sheet should close"
        )
        // The sheet opens with a name filled in, and typing over it can leave its end behind.
        requireExists(
            app.text(carrying: "networkMap_label_summary", matching: ".*Example Office.*"), message: "The Map should show the added network"
        )
        // The phone's own stand-in gateway is 192.0.2.1 (#1071).
        requireExists(
            app.text(carrying: "networkMap_label_summary", matching: "192\\.0\\.2\\.2"), timeout: 20,
            message: "The card should show the added network's gateway, not the phone's"
        )
        requireExists(
            app.text(carrying: "networkMap_label_summary", matching: "Gateway: Reachable"), timeout: 10,
            message: "The card should say the added network's gateway answered"
        )
        captureScreenshot(named: "1026-network-added")
    }

    func testPingGatewayUsesTheStandIn() {
        assertGatewayPingShows("192.0.2.1 • 73 ms")
    }

    func testThePingToolUsesTheStandIn() {
        openTool(card: "tools_card_ping", screen: "screen_pingTool")
        clearAndTypeText("192.0.2.3", into: app.textFields["pingTool_input_host"])
        app.buttons["pingTool_button_run"].tap()
        requireExists(
            app.text(carrying: "pingTool_label_avg", matching: "73\\.0 ms"), timeout: 20,
            message: "The replies should average the stand-in's 73 ms"
        )
        captureScreenshot(named: "1026-ping-average")
        // The packet card's numbers are drawn once they are on screen.
        let loss = app.text(carrying: "toolStats_item_loss", matching: "Loss: 0\\.0%")
        scrollToElement(loss)
        requireExists(loss, message: "No reply should be lost")
        captureScreenshot(named: "1026-ping-tool")
    }
}

/// #1217: both cards round the same reply. The stand-in answers in 4.6 ms.
@MainActor
final class FakePingRoundingUITests: IOSUITestCase {
    override var additionalLaunchEnvironment: [String: String] { ["UITEST_FAKE_PING": "fraction"] }

    func testBothCardsRoundTheGatewayTimeTheSameWay() {
        let gateway = app.text(carrying: "dashboard_label_network", matching: "5 ms")
        requireExists(gateway, timeout: 20, message: "The gateway card should round 4.6 ms to 5")
        let health = app.text(carrying: "dashboard_card_healthScore", matching: ".*Gateway 5ms.*")
        requireExists(health, timeout: 20, message: "The health card should say the same")
        captureScreenshot(named: "1217-rounded")
    }

    /// #1220: the same reply on the Internet Latency card.
    func testTheInternetLatencyCardRoundsToo() {
        scrollToElement(app.byID("dashboard_card_anchorLatency"))
        let values = app.texts(carrying: "dashboard_card_anchorLatency").matching(NSPredicate(format: "label == '5'"))
        let all = XCTNSPredicateExpectation(predicate: NSPredicate(format: "count == 3"), object: values)
        XCTAssertEqual(XCTWaiter().wait(for: [all], timeout: 20), .completed, "Google, Cloudflare and Apple should show 5")
        captureScreenshot(named: "1220-rounded")
    }
}
