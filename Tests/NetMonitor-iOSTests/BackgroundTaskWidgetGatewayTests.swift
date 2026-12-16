import Foundation
import NetMonitorCore
import Testing
@testable import NetMonitor_iOS

/// #722: the widget's gateway latency is what the last finished background detection found. A
/// detection that finds no gateway clears the last network's value; one that never finishes
/// leaves it.
@MainActor
struct BackgroundTaskWidgetGatewayTests {
    private let key = AppSettings.Keys.widgetGatewayLatency
    private let suiteName = "BackgroundTaskWidgetGatewayTests-\(UUID().uuidString)"

    /// Widget defaults of its own, holding the latency an earlier refresh saved.
    private func makeDefaults() throws -> UserDefaults {
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.set("12 ms", forKey: key)
        return defaults
    }

    private func makeService() -> BackgroundTaskService {
        // Never registered, so nothing reaches BGTaskScheduler (#309).
        BackgroundTaskService(registerTask: { _, _, _ in false }, submitTask: { _ in }, cancelTask: { _ in }, flushEvents: {})
    }

    // MARK: - What both tasks save after a finished detection

    @Test func aFinishedDetectionWithNoGatewayClearsTheLastLatency() throws {
        let defaults = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        makeService().saveWidgetGateway(nil, to: defaults)
        #expect(defaults.string(forKey: key) == nil)
    }

    @Test func aGatewayThatDidNotAnswerClearsTheLastLatency() throws {
        let defaults = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        makeService().saveWidgetGateway(GatewayInfo(ipAddress: "192.168.1.1", latency: nil), to: defaults)
        #expect(defaults.string(forKey: key) == nil)
    }

    @Test func aGatewayThatAnsweredSavesItsLatency() throws {
        let defaults = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        makeService().saveWidgetGateway(GatewayInfo(ipAddress: "192.168.1.1", latency: 34), to: defaults)
        #expect(defaults.string(forKey: key) == "34 ms")
    }

    // MARK: - A task that expires during detection saves nothing

    /// A system task stand-in that iOS expires as soon as the handler sets its expiration handler.
    final class ExpiringTask: BackgroundTaskHandle, @unchecked Sendable {
        let completed = AsyncStream<Void>.makeStream()
        var expirationHandler: (() -> Void)? {
            didSet { expirationHandler?() }
        }

        func setTaskCompleted(success: Bool) {
            completed.continuation.yield()
        }
    }

    /// Finds no gateway, and takes until the task has expired to say so.
    @MainActor
    final class SlowGatewayService: GatewayServiceProtocol {
        let gateway: GatewayInfo? = nil
        let isLoading = false
        let latencyHistory: [Double] = []
        let expired: AsyncStream<Void>
        private(set) var sawTheExpiry = false

        init(expired: AsyncStream<Void>) {
            self.expired = expired
        }

        func detectGateway() async {
            sawTheExpiry = await received(1, from: expired)
        }
    }

    @Test func theRefreshTaskExpiredDuringDetectionKeepsTheLastLatency() async throws {
        let defaults = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let task = ExpiringTask()
        let gateway = SlowGatewayService(expired: task.completed.stream)
        await makeService().handleRefreshTask(task, gatewayService: gateway, widgetDefaults: defaults)
        #expect(gateway.sawTheExpiry)
        #expect(defaults.string(forKey: key) == "12 ms")
    }

    @Test func theSyncTaskExpiredDuringDetectionKeepsTheLastLatency() async throws {
        let defaults = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let task = ExpiringTask()
        let gateway = SlowGatewayService(expired: task.completed.stream)
        await makeService().handleSyncTask(task, gatewayService: gateway, widgetDefaults: defaults)
        #expect(gateway.sawTheExpiry)
        #expect(defaults.string(forKey: key) == "12 ms")
    }
}
