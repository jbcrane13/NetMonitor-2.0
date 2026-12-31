import AppKit
import Foundation
import NetMonitorCore
import SwiftData
import Testing
@testable import NetMonitor_macOS

@Suite(.serialized)
@MainActor
struct GatewayLatencyFallbackTests {
    @Test(arguments: [true, false])
    func theGatewayDisplaysOnlyTheRoutersPing(usesFirstHost: Bool) async throws {
        let schema = Schema([NetworkTarget.self, TargetMeasurement.self, SessionRecord.self, LocalDevice.self])
        let configuration = ModelConfiguration(UUID().uuidString, schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [configuration])
        let context = container.mainContext
        let firstHost = "192.0.2.1"
        let routerAddress = usesFirstHost ? firstHost : "192.0.2.254"
        let router = NetworkTarget(name: "Fixture Router", host: routerAddress, targetProtocol: .icmp, checkInterval: 0.2, isEnabled: false)
        let dns = NetworkTarget(name: "Fixture DNS", host: "198.51.100.53", targetProtocol: .icmp, checkInterval: 0.2)
        let web = NetworkTarget(name: "Fixture Web", host: routerAddress, targetProtocol: .http)
        let guessed = NetworkTarget(name: "Fixture First Host", host: firstHost, targetProtocol: .icmp, isEnabled: !usesFirstHost)
        let targets = [dns, web, router, guessed]
        targets.forEach { context.insert($0) }
        try context.save()

        let suite = "GatewayLatencyFallbackTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let profile = fixtureProfile()
        #expect(profile.gatewayIP == firstHost)
        let profiles = NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [profile] })
        let discovery = DeviceDiscoveryCoordinator(
            modelContext: context, bonjourScanner: BonjourDiscoveryService(), networkProfileManager: profiles,
            scanHistory: .forTesting(), dispatcher: DeviceEventDispatcher(), joinClock: .forTests
        )
        let checks = GatewayFixtureChecks(router: routerAddress)
        let session = MonitoringSession(
            modelContext: context, anyHTTPService: checks, anyICMPService: checks, anyTCPService: checks, defaults: defaults
        )
        let popover = MenuBarPopoverView(session: session, deviceDiscovery: discovery, findRouter: { routerAddress }, onClose: {})
        let card = HostedWindow()
        let menu = HostedWindow()
        card.window.setContentSize(NSSize(width: 580, height: 210))
        menu.window.setContentSize(NSSize(width: 360, height: 540))
        HostedWindow.readTextAsAccessibility(true)
        defer {
            session.stopMonitoring()
            card.close()
            menu.close()
            HostedWindow.readTextAsAccessibility(false)
        }

        func render() async throws {
            card.show(NetworkDetailView.gatewayCard(session: session, findRouter: { routerAddress }))
            menu.show(popover)
            try await HostedWindow.waitUntil("both production Gateway displays are visible") {
                card.texts.contains("AVG") && menu.texts.contains("Gateway")
            }
        }

        func unavailable(_ reason: String) async throws {
            try await render()
            #expect(card.texts.contains(reason), "The Gateway card must show \(reason)")
            #expect(menu.texts.contains(reason), "The Gateway popover must show \(reason)")
            #expect(popover.gatewayLatency.current == nil)
            #expect(!card.texts.contains { ["11ms", "19ms", "23ms", "37ms"].contains($0) }, "No unrelated or stale timing in Gateway statistics")
        }

        try await render()
        session.startMonitoring()
        try await HostedWindow.waitUntil("the other targets have answered and the DNS history would draw a graph") {
            session.latestMeasurement(for: web.id)?.latency == 23 && (session.recentLatencies[dns.id]?.count ?? 0) > 1
                && (usesFirstHost || session.latestMeasurement(for: guessed.id)?.latency == 19)
        }
        #expect(session.latestMeasurement(for: dns.id)?.latency == 11)
        #expect(session.latestMeasurement(for: router.id) == nil)
        try await unavailable("No gateway readings")

        router.isEnabled = true
        session.monitorAddedTarget(router)
        try await HostedWindow.waitUntil("the router's first ping times out") { session.latestMeasurement(for: router.id)?.isReachable == false }
        try await unavailable("No reply")
        try picture(card, "1152-card-silent-\(routerAddress)")
        try picture(menu, "1152-menu-silent-\(routerAddress)")

        await checks.setRouterLatency(37)
        try await HostedWindow.waitUntil("the router supplies two real points") { (session.recentLatencies[router.id]?.count ?? 0) > 1 }
        try await render()
        #expect(card.texts.contains("37ms"), "The Gateway card must display the router's own timing")
        #expect(popover.gatewayLatency.current == 37)
        try picture(card, "1152-card-reply-\(routerAddress)")
        try picture(menu, "1152-menu-reply-\(routerAddress)")

        await checks.setRouterLatency(nil)
        try await HostedWindow.waitUntil("the router stops answering") { session.latestMeasurement(for: router.id)?.isReachable == false }
        try await unavailable("No reply")
        await session.stopMonitoringAndWait()
    }

    private func fixtureProfile() -> NetworkProfile {
        NetworkProfile(
            interfaceName: "fixture", ipAddress: "192.0.2.10",
            network: NetworkUtilities.IPv4Network(
                networkAddress: 0xC0000200, broadcastAddress: 0xC00002FF, interfaceAddress: 0xC000020A, netmask: 0xFFFFFF00
            ),
            connectionType: .ethernet, displayName: "Fixture Network"
        )
    }

    private func picture(_ page: HostedWindow, _ name: String) throws {
        guard ProcessInfo.processInfo.environment["NETMONITOR_1152_WINDOW_EVIDENCE"] == "1" else { return }
        let view = try #require(page.window.contentView?.superview)
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        Attachment.record(Array(png), named: "\(name).png")
    }

    // MARK: - NetworkDevicesPanel sort-option coverage
    //
    // Search/filter/sort now live in Core's `DeviceList` (see
    // DeviceListTests in NetMonitorCoreTests), which is exhaustively tested
    // there. `NetworkDevicesPanel.sortOptions` is the app-side detail: which
    // four of Core's six `DeviceSortOrder` cases this panel's picker shows,
    // and what it labels them (`panelLabel`, distinct from `DevicesView`'s
    // `.label` since `.ipAddress` reads "IP" here rather than "IP Address").
    //
    // What we verify here: that subset and its labels/icons are stable (a
    // regression guard against accidental changes that would break UI state
    // restoration / sort-menu rendering).

    @Test func panelSortOrderHasFourCases() {
        // sortOptions is used to build the sort Menu in the view.
        // If the count changes, the menu rendering changes too.
        #expect(NetworkDevicesPanel.sortOptions.count == 4,
                "sortOptions should have exactly 4 cases: status, name, ipAddress, lastSeen")
    }

    @Test func panelSortOrderRawValuesAreStable() {
        // panelLabel values are displayed in the sort Menu label text.
        // Changing them is a user-visible change that should be intentional.
        let expected: [String] = ["Status", "Name", "IP", "Last Seen"]
        let actual = NetworkDevicesPanel.sortOptions.map { $0.panelLabel }
        #expect(actual == expected,
                "sortOptions labels must match the expected display strings")
    }

    @Test func panelSortOrderIconNamesAreNonEmpty() {
        // Each sort order provides a system image name for the Menu icon.
        // An empty string would cause a silent missing-image rendering bug.
        for order in NetworkDevicesPanel.sortOptions {
            #expect(!order.icon.isEmpty,
                    "sortOptions order \(order) should have a non-empty icon name")
        }
    }
}

private actor GatewayFixtureChecks: NetMonitor_macOS.NetworkMonitorService {
    let router: String
    private var routerLatency: Double?

    init(router: String) { self.router = router }

    func setRouterLatency(_ value: Double?) { routerLatency = value }

    func check(request: TargetCheckRequest) async throws -> MeasurementResult {
        let latency: Double? = switch request.host {
        case router: request.targetProtocol == .icmp ? routerLatency : 23
        case "192.0.2.1": 19
        default: 11
        }
        return MeasurementResult(targetID: request.id, timestamp: .now, latency: latency, isReachable: latency != nil, errorMessage: nil)
    }
}
