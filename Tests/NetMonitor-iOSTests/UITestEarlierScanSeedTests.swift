import Foundation
import NetMonitorCore
import SwiftData
import Testing
@testable import NetMonitor_iOS

/// #515 review: the UI-test earlier-scan seed records a scan in the scan history (UserDefaults),
/// which only `--uitesting-reset` clears, and some UI tests launch without it. The next UI-test
/// launch that doesn't ask for the seed forgets it, so a later test's first scan is a baseline again.
@MainActor
final class UITestEarlierScanSeedTests {
    nonisolated let suiteName = "UITestEarlierScanSeedTests.\(UUID().uuidString)"

    deinit {
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
    }

    @Test func aLaunchWithoutTheSeedForgetsTheSeededScan() throws {
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        let schema = AppModelStore.schema
        let container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true))
        let history = ScanHistory(defaults: defaults)

        UITestBootstrap.seedEarlierScanIfNeeded(
            in: ModelContext(container), environment: ["UITEST_SEED_EARLIER_SCAN": "1"], defaults: defaults
        )
        #expect(history.lastScanTime(for: UITestBootstrap.networkProfileID) != nil, "the seed records the earlier scan")

        // The next UI-test launch, without the seed and without a reset.
        UITestBootstrap.seedEarlierScanIfNeeded(in: ModelContext(container), environment: [:], defaults: defaults)
        #expect(history.lastScanTime(for: UITestBootstrap.networkProfileID) == nil, "the seeded scan is forgotten")
    }
}
