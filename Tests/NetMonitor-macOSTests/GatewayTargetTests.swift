import Foundation
import SwiftData
import Testing
import UserNotifications
import NetMonitorCore
@testable import NetMonitor_macOS

@Suite("The app's starting Gateway target (#1141)", .serialized, .timeLimit(.minutes(2)))
@MainActor
struct GatewayTargetSeedTests {
    @Test func aGatewayAddedAloneStaysQuietAway() async throws {
        let schema = Schema([NetworkTarget.self, TargetMeasurement.self, SessionRecord.self, LocalDevice.self])
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(
            UUID().uuidString, schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none
        ))
        let context = container.mainContext
        let defaults = InMemoryDefaults()
        let home = "192.0.2.1"
        context.insert(NetworkTarget(name: "Example DNS", host: "192.0.2.53", targetProtocol: .icmp, isEnabled: false))
        try context.save()
        defaults.set(true, forKey: DefaultTargetsProvider.gatewayWaitsKey)
        try DefaultTargetsProvider.addMissing(to: context, gatewayOnly: true, defaults: defaults) { home }
        let saved = try context.fetch(FetchDescriptor<NetworkTarget>())
        #expect(saved.count == 2)
        let gateway = try #require(saved.first { $0.name == "Gateway" })
        #expect(gateway.host == home)

        let failedChecks = GatewayFailedChecks()
        let session = MonitoringSession(
            modelContext: context, anyHTTPService: failedChecks, anyICMPService: failedChecks, anyTCPService: failedChecks,
            defaults: defaults
        )
        let poster = GatewayPoster()
        let alerts = MacAlertDispatcher(
            service: NotificationService(poster: poster, defaults: defaults), store: AlertRuleStore(defaults: defaults), defaults: defaults
        )
        alerts.attach(to: session, discovery: nil)
        session.startMonitoring()
        defer { session.stopMonitoring() }
        try await HostedWindow.waitUntil("Gateway's check finished") { session.latestResults[gateway.id] != nil }
        #expect(poster.titles.isEmpty)
        #expect(session.latestResults[gateway.id] == nil)
        #expect(try context.fetchCount(FetchDescriptor<TargetMeasurement>()) == 0)
        await session.stopMonitoringAndWait()
    }
}

@MainActor
private final class GatewayPoster: NotificationRequestPosting {
    private(set) var titles: [String] = []

    func post(_ request: UNNotificationRequest) {
        titles.append(request.content.title)
    }
}

private struct GatewayFailedChecks: NetMonitor_macOS.NetworkMonitorService {
    func check(request: TargetCheckRequest) async throws -> MeasurementResult {
        MeasurementResult(targetID: request.id, timestamp: Date(), latency: nil, isReachable: false, errorMessage: nil)
    }
}
