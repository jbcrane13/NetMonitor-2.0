import Foundation
import NetworkScanKit
import SwiftData
import Testing
@testable import NetMonitor_iOS
@testable import NetMonitorCore

/// #897: the device page saves what a lookup found only if its browse could have found anything.
/// The real service with fake browsers: no DNS-SD, no Local Network prompt. Each lookup takes the
/// page's 10 s window.
@Suite("Device detail browse state", .serialized)
@MainActor
struct DeviceDetailBrowseStateTests {
    private static let saved = ["Camera (_rtsp._tcp)"]

    @MainActor
    private struct Page {
        let browsers = StateBrowsers()
        let container: ModelContainer
        let viewModel: DeviceDetailViewModel

        init() throws {
            let tests = DeviceDetailViewModelTests()
            let (container, context) = try tests.makeInMemoryStore()
            self.container = container
            let discovery = MockDeviceDiscoveryService()
            viewModel = tests.makeViewModel(
                bonjourService: BonjourDiscoveryService(makeBrowser: browsers.make), deviceDiscoveryService: discovery
            )
            tests.openListed(viewModel, in: discovery, ip: "192.168.1.88", mac: "AA:BB", context: context)
            viewModel.device?.discoveredServices = DeviceDetailBrowseStateTests.saved
        }

        /// Starts a lookup and returns once its first six browsers have started.
        func lookUp() async throws -> Task<Void, Never> {
            let lookup = Task { await viewModel.discoverServices() }
            await waitUntil({ browsers.started.count >= 6 }, timeout: .seconds(5))
            // waitUntil returns on timeout too: without browsers, nothing below would be exercised.
            try #require(browsers.started.count >= 6)
            return lookup
        }
    }

    @Test(arguments: [
        ([BonjourChange.Kind.unready], false),
        ([.ready, .unready], false),
        ([.ready], true)
    ])
    func savedServicesGoOnlyWhenTheBrowseWasUsable(states: [BonjourChange.Kind], clears: Bool) async throws {
        let page = try Page()
        let lookup = try await page.lookUp()

        for state in states {
            page.browsers.reportAll(state)
        }
        await lookup.value

        #expect(page.viewModel.device?.discoveredServices == (clears ? [] : Self.saved))
    }

    @Test func aServiceFoundBeforeEveryBrowserWaitsIsNotSaved() async throws {
        let page = try Page()
        let lookup = try await page.lookUp()

        page.browsers.reportAll(.ready)
        page.browsers.find("nm-test-897")
        page.browsers.reportAll(.unready)
        await lookup.value

        // A partial list could replace a fuller one.
        #expect(page.viewModel.device?.discoveredServices == Self.saved)
    }

    /// #894: a second call used to replace the first browse, whose early end then cleared the list.
    @Test func aSecondTapWhileALookupRunsLeavesItAlone() async throws {
        let page = try Page()
        let first = try await page.lookUp()
        page.browsers.reportAll(.ready)

        // Returns while the first lookup still runs.
        await page.viewModel.discoverServices()

        #expect(page.browsers.started.count == 6, "no second browse")
        #expect(page.browsers.cancelled == 0, "the first browse was stopped")
        #expect(page.viewModel.isDiscovering)
        #expect(page.viewModel.device?.discoveredServices == Self.saved)
        await first.value
        // The first lookup's result, nothing found by a ready browse, is saved.
        #expect(page.viewModel.device?.discoveredServices == [])
    }
}

private final class StateBrowsers: @unchecked Sendable {
    private let lock = NSLock()
    private var reports: [@Sendable ([BonjourChange]) -> Void] = []
    private var types: [String] = []
    private var cancels = 0

    var make: BonjourBrowserMaker {
        { [self] type, report in StateBrowser { self.add(type, report) } onCancel: { self.cancel() } }
    }

    var started: [String] {
        lock.withLock { types }
    }

    var cancelled: Int {
        lock.withLock { cancels }
    }

    func reportAll(_ kind: BonjourChange.Kind) {
        let all = lock.withLock { Array(zip(types, reports)) }
        for (type, report) in all {
            report([BonjourChange(kind: kind, name: "", type: type)])
        }
    }

    func find(_ name: String) {
        let (type, report) = lock.withLock { (types[0], reports[0]) }
        report([BonjourChange(kind: .added, name: name, type: type)])
    }

    private func add(_ type: String, _ report: @escaping @Sendable ([BonjourChange]) -> Void) {
        lock.withLock {
            types.append(type)
            reports.append(report)
        }
    }

    private func cancel() {
        lock.withLock { cancels += 1 }
    }
}

private struct StateBrowser: BonjourBrowsing {
    let onStart: @Sendable () -> Void
    let onCancel: @Sendable () -> Void

    func start(queue _: DispatchQueue) {
        onStart()
    }

    func cancel() {
        onCancel()
    }
}
