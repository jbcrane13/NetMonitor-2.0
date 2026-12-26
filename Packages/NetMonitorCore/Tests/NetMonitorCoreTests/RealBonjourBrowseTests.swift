import Foundation
@testable import NetMonitorCore
import Testing

/// #886: one browse against the system's Bonjour service, for a change to how browsers report:
/// fakes skip the conversion of Apple's results. Off unless asked for. Advertise first, under a
/// made-up host so none of this machine's details go out:
/// `dns-sd -P nm-test-886 _http._tcp local 9 nm-test-886.local 127.0.0.1 model=nm886`.
/// Stop it once the file named by `NM_REAL_BROWSE_FOUND` appears. Under xcodebuild, set
/// `TEST_RUNNER_NM_REAL_BROWSE_FOUND`.
/// It looks at that one service and records nothing else the browse sees.
@Suite("Real Bonjour browse")
@MainActor
struct RealBonjourBrowseTests {
    nonisolated private static let found = ProcessInfo.processInfo.environment["NM_REAL_BROWSE_FOUND"]

    @Test(.enabled(if: found != nil))
    func theThrowawayServiceAppearsWithItsRecordsAndGoes() async throws {
        let bonjour = BonjourDiscoveryService()
        bonjour.startDiscovery(serviceType: "_http._tcp")
        defer { bonjour.stopDiscovery() }
        await bonjour.browsersStarted()
        func ours() -> BonjourService? {
            bonjour.discoveredServices.first { $0.name == "nm-test-886" }
        }
        func wait(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(30)
            while !condition(), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(100))
            }
        }

        try await wait { ours()?.txtRecords.isEmpty == false }
        #expect(ours()?.txtRecords == ["model": "nm886"])
        let marker = try #require(Self.found)
        #expect(FileManager.default.createFile(atPath: marker, contents: nil))

        try await wait { ours() == nil }
        #expect(ours() == nil, "the removed service is still listed")
    }
}
