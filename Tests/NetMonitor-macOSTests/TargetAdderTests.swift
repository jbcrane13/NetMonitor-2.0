import Foundation
import SwiftData
import Testing
import NetMonitorCore
@testable import NetMonitor_macOS

private actor ReachableService: NetMonitor_macOS.NetworkMonitorService {
    func check(request: TargetCheckRequest) async throws -> MeasurementResult {
        MeasurementResult(targetID: request.id, timestamp: Date(), latency: 12, isReachable: true, errorMessage: nil)
    }
}

@MainActor
private func waitUntil(timeout: Duration = .seconds(10), _ condition: () -> Bool) async {
    let deadline = ContinuousClock.now + timeout
    while !condition(), ContinuousClock.now < deadline {
        try? await Task.sleep(for: .milliseconds(10))
    }
}

@Suite(.serialized)
@MainActor
struct TargetAdderTests {

    // MARK: Add to Targets while monitoring (#563)

    @Test func targetAddedWhileMonitoringGetsAMeasurementWithoutRestart() async throws {
        let (container, context) = try makeStore()
        _ = container
        let first = NetworkTarget(name: "Router", host: "192.168.1.1", targetProtocol: .icmp, checkInterval: 60, isEnabled: true)
        context.insert(first)
        try context.save()

        let session = makeSession(context)
        session.startMonitoring()
        await waitUntil { session.latestResults[first.id] != nil }

        let added = NetworkTarget(name: "Printer", host: "192.168.1.50", targetProtocol: .icmp, checkInterval: 60, isEnabled: true)
        try TargetAdder.add(added, to: context, session: session)
        await waitUntil { session.latestResults[added.id] != nil }

        #expect(session.isMonitoring == true)
        #expect(session.latestResults[added.id]?.isReachable == true)
        await session.stopMonitoringAndWait()
    }

    @Test func targetAddedWithoutASessionIsStillSaved() throws {
        let (container, context) = try makeStore()
        _ = container
        let added = NetworkTarget(name: "Printer", host: "192.168.1.50", targetProtocol: .icmp, isEnabled: true)
        try TargetAdder.add(added, to: context, session: nil)
        #expect(try context.fetch(FetchDescriptor<NetworkTarget>()).count == 1)
    }

    private func makeSession(_ context: ModelContext) -> MonitoringSession {
        let stub = ReachableService()
        return MonitoringSession(modelContext: context, anyHTTPService: stub, anyICMPService: stub, anyTCPService: stub)
    }

    private func makeStore() throws -> (ModelContainer, ModelContext) {
        let schema = Schema([NetworkTarget.self, TargetMeasurement.self, SessionRecord.self])
        let config = ModelConfiguration(UUID().uuidString, schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [config])
        return (container, container.mainContext)
    }
}
