import NetMonitorCore
import SwiftUI
import Testing
@testable import NetMonitor_macOS

/// A tool card opens its tool when an assistive client presses it (#960).
@Suite("Tool card press (#960)", .serialized, .timeLimit(.minutes(2)))
@MainActor
struct ToolCardPressTests {
    /// In the real main window: ⌘3 opens Tools, and pressing the card opens its tool.
    @Test(arguments: [
        (NetworkTool.wifiHeatmap, "heatmap_button_import"),
        (.subnetCalculator, "subnetCalc_textfield_cidr")
    ])
    func pressingACardOpensItsTool(tool: NetworkTool, control: String) async throws {
        UITestHeatmapAdvisor.reset(arguments: ["--uitesting", "--uitest-insight=unavailable"])
        defer { UITestHeatmapAdvisor.reset(arguments: ProcessInfo.processInfo.arguments) }
        HostedWindow.readTextAsAccessibility(true)
        defer { HostedWindow.readTextAsAccessibility(false) }
        let (container, _) = try DeviceDiscoveryCoordinatorReconcileTests().makeStore()
        HostedPageStores.keep(container)
        let heatmap = KeptHeatmap {
            WiFiHeatmapViewModel(heatmapService: MockNoSignal(), insightService: UnavailableInsightService(), seededSurvey: nil)
        }
        let hosted = HostedWindow()
        defer { hosted.close() }
        hosted.show(
            ContentView(heatmap: heatmap)
                .environment(NetworkProfileManager(userDefaults: InMemoryDefaults(), activeProfilesProvider: { [] }))
                .modelContainer(container)
        )
        // ⌘3 does nothing until the window has settled, so press until Tools is there.
        try await HostedWindow.waitUntil("Tools opens") {
            if hosted.element(tool.cardIdentifier) == nil { hosted.pressCommand("3") }
            return hosted.element(tool.cardIdentifier) != nil
        }

        #expect(hosted.text(tool.cardIdentifier)?.hasPrefix(tool.rawValue) == true, "The spoken name starts with the tool's name")
        _ = hosted.element(tool.cardIdentifier)?.perform(NSSelectorFromString("accessibilityPerformPress"))
        try await HostedWindow.waitUntil("\(tool.rawValue) opens") { hosted.element(control) != nil }
        #expect(hosted.element(tool.cardIdentifier) == nil, "Tools has gone")
    }
}
