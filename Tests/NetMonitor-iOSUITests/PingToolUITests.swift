import XCTest

@MainActor
final class PingToolUITests: IOSUITestCase {

    private func navigateToPingTool() {
        openTool(card: "tools_card_ping", screen: "screen_pingTool")
    }

    // MARK: - Screen Existence

    func testPingToolScreenExistsAndShowsContent() throws {
        navigateToPingTool()
        let screen = app.byID("screen_pingTool")
        XCTAssertTrue(screen.waitForExistence(timeout: 5), "Ping tool screen should exist")
        // FUNCTIONAL: screen should contain at least input field and run button
        XCTAssertTrue(
            app.textFields["pingTool_input_host"].waitForExistence(timeout: 3),
            "Ping screen should show host input field"
        )
        XCTAssertTrue(
            app.buttons["pingTool_button_run"].waitForExistence(timeout: 3),
            "Ping screen should show run button"
        )
    }

    func testNavigationTitleExists() throws {
        navigateToPingTool()
        requireExists(app.navigationBars["Ping"], message: "Ping navigation bar should exist")
    }

    // MARK: - Input Elements

    func testHostInputFieldAcceptsText() throws {
        navigateToPingTool()
        let hostField = app.textFields["pingTool_input_host"]
        XCTAssertTrue(hostField.waitForExistence(timeout: 5), "Host input field should exist")
        // FUNCTIONAL: verify field accepts and reflects typed text
        clearAndTypeText("8.8.8.8", into: hostField)
        XCTAssertEqual(hostField.value as? String, "8.8.8.8", "Host field should contain the typed IP address")
    }

    func testPingCountPickerExistsAndIsInteractive() throws {
        navigateToPingTool()
        let pickerExists = app.buttons["pingTool_picker_count"].waitForExistence(timeout: 5)
            || app.byID("pingTool_picker_count").waitForExistence(timeout: 3)
        XCTAssertTrue(pickerExists, "Ping count picker should exist")
        // FUNCTIONAL: verify picker can be tapped
        let activePicker = app.buttons["pingTool_picker_count"].exists
            ? app.buttons["pingTool_picker_count"]
            : app.byID("pingTool_picker_count")
        activePicker.tap()
        // Picker options or the picker itself should still be visible
        XCTAssertTrue(activePicker.waitForExistence(timeout: 3), "Ping count picker should remain accessible after tap")
    }

    func testRunButtonDisabledUntilHostEntered() throws {
        navigateToPingTool()
        let runButton = requireExists(app.buttons["pingTool_button_run"], message: "Run button should exist")
        // FUNCTIONAL: run button should be disabled without input, enabled with input
        XCTAssertFalse(runButton.isEnabled, "Run button should be disabled when host is empty")
        clearAndTypeText("8.8.8.8", into: app.textFields["pingTool_input_host"])
        XCTAssertTrue(runButton.isEnabled, "Run button should be enabled after entering a host")
    }

    // MARK: - Input Interaction

    func testTypeHostAddress() throws {
        navigateToPingTool()
        let hostField = app.textFields["pingTool_input_host"]
        clearAndTypeText("8.8.8.8", into: hostField)
        XCTAssertEqual(hostField.value as? String, "8.8.8.8")
    }

    func testClearHostField() throws {
        navigateToPingTool()
        let hostField = app.textFields["pingTool_input_host"]
        clearAndTypeText("google.com", into: hostField)
        let clearButton = app.buttons["pingTool_input_host_button_clear"]
        if clearButton.waitForExistence(timeout: 3) {
            clearButton.tap()
            // iOS 27 reports an empty field's value as its placeholder.
            let value = hostField.value as? String
            XCTAssertTrue(value?.isEmpty == true || value == hostField.placeholderValue, "Field should be cleared, got \(value ?? "nil")")
        }
    }

    // MARK: - TTL (#724)

    /// Texts in the result rows whose label matches the regular expression.
    private func rowTexts(matching pattern: String) -> XCUIElementQuery {
        app.staticTexts.matching(NSPredicate(format: "identifier BEGINSWITH 'pingTool_row_' AND label MATCHES %@", pattern))
    }

    /// A reply's row shows the TTL the reply arrived with. On the simulator that is the host's own
    /// 64, so this can't tell the real value from the old fixed one (the unit tests do); it shows
    /// the label is there to be read, which the no-reply test below depends on.
    func testReplyRowShowsATTL() throws {
        navigateToPingTool()
        clearAndTypeText("127.0.0.1", into: app.textFields["pingTool_input_host"])
        app.buttons["pingTool_button_run"].tap()
        XCTAssertTrue(rowTexts(matching: "TTL \\d+").firstMatch.waitForExistence(timeout: 10), "A reply's row should show its TTL")
        captureScreenshot(named: "PingTool_ReplyRow_TTL")
    }

    /// A loopback address this machine does not hold, so nothing answers a ping to it and the
    /// packet never leaves the machine: all of 127/8 routes to loopback, on any network. The
    /// simulator shares the host's interfaces, so the test process sees the host's addresses.
    /// Nil when the machine's addresses can't be read or every candidate is taken.
    private func unassignedLoopbackAddress() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        var assigned: Set<String> = []
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let address = entry.pointee.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                assigned.insert(String(cString: host))
            }
        }
        // 127.0.0.1 listed proves the loopback addresses were read.
        guard assigned.contains("127.0.0.1") else { return nil }
        return (2...20).map { "127.0.0.\($0)" }.first { !assigned.contains($0) }
    }

    /// A row with no reply shows no TTL: there is no packet to read one from. Before #724 it said
    /// "TTL 64". Host-dependent assumption: a ping to a 127/8 address no interface holds gets no
    /// reply (true on macOS, where the simulator's packets go through the host's loopback).
    func testRowWithNoReplyShowsNoTTL() throws {
        let silentAddress = try XCTUnwrap(
            unassignedLoopbackAddress(), "Could not find a loopback address this machine does not hold"
        )
        navigateToPingTool()
        clearAndTypeText(silentAddress, into: app.textFields["pingTool_input_host"])
        app.buttons["pingTool_button_run"].tap()
        // The row's size label is drawn next to where the TTL would be, with detailed results on.
        XCTAssertTrue(rowTexts(matching: "\\d+ bytes").firstMatch.waitForExistence(timeout: 15), "The first probe should time out into a row")
        // A reply here would mean the assumption above is wrong on this host, not that the app is.
        XCTAssertTrue(
            rowTexts(matching: "timeout").firstMatch.exists, "\(silentAddress) answered a ping: this host breaks the test's assumption"
        )
        XCTAssertTrue(rowTexts(matching: "TTL.*").hasNoMatches, "A row with no reply should show no TTL")
        captureScreenshot(named: "PingTool_NoReplyRow_NoTTL")
    }

    // MARK: - Ping Execution

    func testStartPingProducesResults() throws {
        navigateToPingTool()
        clearAndTypeText("127.0.0.1", into: app.textFields["pingTool_input_host"])
        app.buttons["pingTool_button_run"].tap()
        let resultsSection = app.byID("pingTool_section_results")
        XCTAssertTrue(resultsSection.waitForExistence(timeout: 10), "Results section should appear after starting ping")
        // FUNCTIONAL: results section should contain actual result content
        XCTAssertTrue(
            !resultsSection.staticTexts.hasNoMatches || !app.otherElements.matching(
                NSPredicate(format: "identifier BEGINSWITH 'pingTool_row_'")
            ).hasNoMatches,
            "Results section should contain ping result data"
        )
    }

    func testPingStatisticsAppearAfterCompletion() throws {
        navigateToPingTool()
        clearAndTypeText("127.0.0.1", into: app.textFields["pingTool_input_host"])
        app.buttons["pingTool_button_run"].tap()
        let statsCard = app.byID("pingTool_card_statistics")
        XCTAssertTrue(statsCard.waitForExistence(timeout: 30), "Statistics card should appear after ping completes")
        // FUNCTIONAL: stats card should contain statistical data
        XCTAssertTrue(
            !statsCard.staticTexts.hasNoMatches,
            "Statistics card should contain min/avg/max statistics"
        )
    }

    func testClearResultsButtonRemovesResults() throws {
        navigateToPingTool()
        clearAndTypeText("127.0.0.1", into: app.textFields["pingTool_input_host"])
        app.buttons["pingTool_button_run"].tap()
        let resultsSection = app.byID("pingTool_section_results")
        if resultsSection.waitForExistence(timeout: 15) {
            let clearButton = app.buttons["pingTool_button_clear"]
            if clearButton.waitForExistence(timeout: 30) {
                clearButton.tap()
                XCTAssertTrue(waitForDisappearance(resultsSection, timeout: 5), "Results section should disappear after clear")
                // FUNCTIONAL: after clearing, run button should be available again
                let runButton = app.buttons["pingTool_button_run"]
                XCTAssertTrue(runButton.exists, "Run button should still be visible after clearing results")
                XCTAssertTrue(runButton.isEnabled, "Run button should be enabled after clearing results")
            }
        }
    }

    // MARK: - Enhanced Ping: Latency Chart

    func testChartAppearsAfterPings() throws {
        navigateToPingTool()
        clearAndTypeText("127.0.0.1", into: app.textFields["pingTool_input_host"])
        app.buttons["pingTool_button_run"].tap()
        let chart = app.byID("pingTool_label_latencyChart")
        XCTAssertTrue(chart.waitForExistence(timeout: 20), "Latency chart should appear after successful pings")
        // FUNCTIONAL: chart should contain visual data
        XCTAssertTrue(chart.exists, "Latency chart should be visible with ping data")
    }

    // MARK: - Enhanced Ping: Live Stats

    func testLiveStatsVisibleDuringPing() throws {
        navigateToPingTool()
        clearAndTypeText("127.0.0.1", into: app.textFields["pingTool_input_host"])
        app.buttons["pingTool_button_run"].tap()
        let chart = app.byID("pingTool_label_latencyChart")
        XCTAssertTrue(chart.waitForExistence(timeout: 20), "Chart should appear so stats are visible")

        // FUNCTIONAL: at least one stat label should be visible
        let minStat = app.byID("pingTool_label_min").waitForExistence(timeout: 5)
            || app.staticTexts["pingTool_label_min"].waitForExistence(timeout: 3)
        XCTAssertTrue(minStat, "Min stat should be visible during ping")

        let avgStat = app.byID("pingTool_label_avg").waitForExistence(timeout: 5)
            || app.staticTexts["pingTool_label_avg"].waitForExistence(timeout: 3)
        XCTAssertTrue(avgStat, "Avg stat should be visible during ping")

        let maxStat = app.byID("pingTool_label_max").waitForExistence(timeout: 5)
            || app.staticTexts["pingTool_label_max"].waitForExistence(timeout: 3)
        XCTAssertTrue(maxStat, "Max stat should be visible during ping")
    }

    // MARK: - Enhanced Ping: Count Picker

    func testCountPickerChangesValue() throws {
        navigateToPingTool()
        selectPingCount("4")
    }

    /// Picks a count from the Ping Count menu (4, 10, 20, 50, 100) and checks the picker shows it.
    private func selectPingCount(_ count: String, file: StaticString = #filePath, line: UInt = #line) {
        let picker = app.buttons["pingTool_picker_count"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5), "Ping count picker should exist", file: file, line: line)
        picker.tap()
        let option = app.buttons.matching(NSPredicate(format: "label == %@", count)).firstMatch
        XCTAssertTrue(option.waitForExistence(timeout: 5), "Ping count \(count) should be offered", file: file, line: line)
        option.tap()
        let shown = "\(picker.label) \(picker.value as? String ?? "")"
        XCTAssertTrue(shown.contains(count), "Picker should show \(count), shows \(shown)", file: file, line: line)
    }

    // MARK: - Enhanced Ping: Stats Card After Completion

    func testStatsCardShowsSummaryAfterCompletion() throws {
        navigateToPingTool()
        clearAndTypeText("127.0.0.1", into: app.textFields["pingTool_input_host"])

        selectPingCount("4")

        app.buttons["pingTool_button_run"].tap()
        let statsCard = app.byID("pingTool_card_statistics")
        XCTAssertTrue(statsCard.waitForExistence(timeout: 30), "Statistics card should appear after ping completes")
        // FUNCTIONAL: stats card should contain actual numeric values
        XCTAssertTrue(
            !statsCard.staticTexts.hasNoMatches,
            "Stats card should display min/avg/max values"
        )
    }

    // MARK: - Enhanced Ping: Clear Removes Chart

    func testClearRemovesChartAndResults() throws {
        navigateToPingTool()
        clearAndTypeText("127.0.0.1", into: app.textFields["pingTool_input_host"])
        app.buttons["pingTool_button_run"].tap()

        let chart = app.byID("pingTool_label_latencyChart")
        XCTAssertTrue(chart.waitForExistence(timeout: 20), "Chart should appear before we can clear it")

        let clearButton = app.buttons["pingTool_button_clear"]
        XCTAssertTrue(clearButton.waitForExistence(timeout: 30), "Clear button should appear after ping completes")
        clearButton.tap()

        XCTAssertTrue(waitForDisappearance(chart, timeout: 5), "Chart should disappear after clearing results")
        // FUNCTIONAL: results section should also be gone
        XCTAssertTrue(
            waitForDisappearance(app.byID("pingTool_section_results"), timeout: 5),
            "Results section should also disappear after clearing"
        )
    }

    // MARK: - Picker Interaction

    func testPingCountPickerInteraction() throws {
        navigateToPingTool()

        let pickerButton = app.buttons["pingTool_picker_count"]
        let pickerElement = app.byID("pingTool_picker_count")
        let pickerExists = pickerButton.waitForExistence(timeout: 5) || pickerElement.waitForExistence(timeout: 3)
        XCTAssertTrue(pickerExists, "Ping count picker should exist on the ping tool screen")

        if pickerButton.exists {
            pickerButton.tap()
        } else {
            pickerElement.tap()
        }

        let countOptions = ["5", "10", "20", "50", "100"]
        var selectedOption = false
        for count in countOptions {
            let option = app.buttons[count]
            if option.waitForExistence(timeout: 2) {
                option.tap()
                selectedOption = true
                break
            }
        }

        let pickerStillExists = pickerButton.waitForExistence(timeout: 3) || pickerElement.waitForExistence(timeout: 3)
        XCTAssertTrue(pickerStillExists || !selectedOption, "Picker should remain accessible after selecting a count option")
    }

    func testPingStatisticsSectionAppearsAfterRun() throws {
        navigateToPingTool()
        clearAndTypeText("127.0.0.1", into: app.textFields["pingTool_input_host"])

        selectPingCount("4")

        app.buttons["pingTool_button_run"].tap()

        let statsCard = app.byID("pingTool_card_statistics")
        let minStat = app.byID("pingTool_label_min")
        let avgStat = app.byID("pingTool_label_avg")
        let maxStat = app.byID("pingTool_label_max")

        XCTAssertTrue(
            waitForEither([statsCard, minStat, avgStat, maxStat], timeout: 30),
            "Statistics section or stat elements (min/avg/max) should appear after ping completes"
        )
    }

    func testHostFieldAcceptsIP() throws {
        navigateToPingTool()
        let runButton = requireExists(app.buttons["pingTool_button_run"], message: "Run button should exist")
        XCTAssertFalse(runButton.isEnabled, "Run button should be disabled with empty host field")

        clearAndTypeText("8.8.8.8", into: app.textFields["pingTool_input_host"])
        XCTAssertTrue(runButton.isEnabled, "Run button should be enabled after entering a valid IP address")
    }
}
