import Testing
import Foundation
@testable import NetworkScanKit

/// Every test that runs `execute` builds its phase with `makeOfflinePhase`, whose resolver,
/// host-name lookup and `_device-info` query are recorded stubs. The public initializer's real
/// DNS-SD resolver would send these synthetic names to mDNSResponder, and a LAN responder that
/// answered one with a host outside `.local` would send that host's address lookup to ordinary
/// DNS before the subnet filter runs.
@Suite("BonjourScanPhase")
struct BonjourScanPhaseTests {

    // MARK: - Phase metadata

    @Test("id is 'bonjour'")
    func phaseIDIsBonjour() {
        let phase = BonjourScanPhase(serviceProvider: { [] })
        #expect(phase.id == "bonjour")
    }

    @Test("displayName is 'Bonjour discovery…'")
    func phaseDisplayName() {
        let phase = BonjourScanPhase(serviceProvider: { [] })
        #expect(phase.displayName == "Bonjour discovery…")
    }

    @Test("weight is 0.13")
    func phaseWeight() {
        let phase = BonjourScanPhase(serviceProvider: { [] })
        #expect(phase.weight == 0.13)
    }

    @Test("weight is positive")
    func phaseWeightIsPositive() {
        let phase = BonjourScanPhase(serviceProvider: { [] })
        #expect(phase.weight > 0)
    }

    @Test("conforms to ScanPhase protocol")
    func conformsToScanPhase() {
        let phase: any ScanPhase = BonjourScanPhase(serviceProvider: { [] })
        #expect(phase.id == "bonjour")
        #expect(phase.displayName == "Bonjour discovery…")
        #expect(phase.weight == 0.13)
    }

    // MARK: - Init with serviceProvider

    @Test("init with serviceProvider and no stopProvider")
    func initWithoutStopProvider() {
        let phase = BonjourScanPhase(serviceProvider: { [] })
        #expect(phase.id == "bonjour")
    }

    @Test("init with serviceProvider and stopProvider")
    func initWithStopProvider() {
        let phase = BonjourScanPhase(
            serviceProvider: { [] },
            stopProvider: {}
        )
        #expect(phase.id == "bonjour")
    }

    // MARK: - Execute with empty services

    @Test("execute with empty serviceProvider completes and reports progress")
    func executeWithEmptyServices() async {
        let calls = BonjourCallLog()
        let phase = makeOfflinePhase(services: [], calls: calls)
        let context = ScanContext(
            hosts: [],
            subnetFilter: { _ in true },
            localIP: nil,
            requiredInterfaceType: .wifi
        )
        let accumulator = ScanAccumulator()
        let collector = BonjourProgressCollector()

        await phase.execute(context: context, accumulator: accumulator) { progress in
            await collector.append(progress)
        }

        #expect(await accumulator.isEmpty)
        #expect(await calls.resolves.isEmpty, "nothing to resolve")
        let values = await collector.values
        #expect(values.first == 0.0)
        #expect(values.last == 1.0)
    }

    @Test("execute with empty services calls stopProvider")
    func executeWithEmptyServicesCallsStopProvider() async {
        let stopCalled = BonjourStopFlag()
        let phase = makeOfflinePhase(services: [], stopProvider: { await stopCalled.mark() }, calls: BonjourCallLog())
        let context = ScanContext(
            hosts: [],
            subnetFilter: { _ in true },
            localIP: nil,
            requiredInterfaceType: .wifi
        )
        let accumulator = ScanAccumulator()

        await phase.execute(context: context, accumulator: accumulator) { _ in }

        #expect(await stopCalled.wasCalled)
    }

    // MARK: - Execute with services that resolve to out-of-subnet IPs

    @Test("execute with services that are all filtered out by subnetFilter")
    func executeWithAllServicesFilteredOut() async {
        let services = [
            BonjourServiceInfo(name: "Device1", type: "_http._tcp.", domain: "local."),
            BonjourServiceInfo(name: "Device2", type: "_http._tcp.", domain: "local.")
        ]
        let calls = BonjourCallLog()
        let phase = makeOfflinePhase(services: services, calls: calls)
        let context = ScanContext(
            hosts: [],
            subnetFilter: { _ in false },  // reject all IPs
            localIP: nil,
            requiredInterfaceType: .wifi
        )
        let accumulator = ScanAccumulator()
        let collector = BonjourProgressCollector()

        await phase.execute(context: context, accumulator: accumulator) { progress in
            await collector.append(progress)
        }

        // Both services resolved to an address, and the filter rejected it. (Services resolve
        // concurrently, so the order is not fixed.)
        #expect(await calls.resolves.sorted() == ["Device1|_http._tcp.", "Device2|_http._tcp."])
        #expect(await calls.lookups.sorted() == ["device1.local.", "device2.local."])
        // No devices should be added when subnetFilter rejects all
        #expect(await accumulator.isEmpty)
        #expect(await calls.queries.isEmpty, "a filtered-out service never gets a model query")

        let values = await collector.values
        #expect(values.first == 0.0)
        #expect(values.last == 1.0)
    }

    // MARK: - Execute with reject-all filter and services present

    @Test("execute completes with services present but subnet filter rejecting all")
    func executeWithServicesButFilterRejectsAll() async {
        let services = [
            BonjourServiceInfo(name: "Printer", type: "_ipp._tcp.", domain: "local.")
        ]
        let calls = BonjourCallLog()
        let phase = makeOfflinePhase(services: services, calls: calls)
        let context = ScanContext(
            hosts: [],
            subnetFilter: { _ in false },
            localIP: nil,
            requiredInterfaceType: .wifi
        )
        let accumulator = ScanAccumulator()

        await phase.execute(context: context, accumulator: accumulator) { _ in }

        #expect(await calls.resolves == ["Printer|_ipp._tcp."])
        #expect(await accumulator.isEmpty)
    }

    // MARK: - Deduplication of services

    @Test("duplicate services are deduplicated")
    func duplicateServicesAreDeduplicated() async {
        let services = [
            BonjourServiceInfo(name: "Device", type: "_http._tcp.", domain: "local."),
            BonjourServiceInfo(name: "Device", type: "_http._tcp.", domain: "local."),
            BonjourServiceInfo(name: "Device", type: "_http._tcp.", domain: "local.")
        ]
        let calls = BonjourCallLog()
        let phase = makeOfflinePhase(services: services, calls: calls)
        let context = ScanContext(
            hosts: [],
            subnetFilter: { _ in false },
            localIP: nil,
            requiredInterfaceType: .wifi
        )
        let accumulator = ScanAccumulator()
        let collector = BonjourProgressCollector()

        await phase.execute(context: context, accumulator: accumulator) { progress in
            await collector.append(progress)
        }

        #expect(await calls.resolves == ["Device|_http._tcp."], "three copies of one service resolve once")
        #expect(await accumulator.isEmpty)
        let values = await collector.values
        #expect(values.first == 0.0)
        #expect(values.last == 1.0)
    }

    @Test("services with same name but different type are not deduplicated")
    func servicesWithSameNameDifferentTypeNotDeduplicated() async {
        let services = [
            BonjourServiceInfo(name: "Device", type: "_http._tcp.", domain: "local."),
            BonjourServiceInfo(name: "Device", type: "_ipp._tcp.", domain: "local.")
        ]
        let calls = BonjourCallLog()
        let phase = makeOfflinePhase(services: services, calls: calls)
        let context = ScanContext(
            hosts: [],
            subnetFilter: { _ in false },
            localIP: nil,
            requiredInterfaceType: .wifi
        )
        let accumulator = ScanAccumulator()

        await phase.execute(context: context, accumulator: accumulator) { _ in }

        #expect(await calls.resolves.sorted() == ["Device|_http._tcp.", "Device|_ipp._tcp."], "each type resolves")
        #expect(await accumulator.isEmpty, "no IPs match the filter")
    }

    // MARK: - Progress reporting

    @Test("execute with reject-all filter still reports full progress range")
    func executeReportsFullProgressRange() async {
        let services = [
            BonjourServiceInfo(name: "Device", type: "_http._tcp.", domain: "local.")
        ]
        let calls = BonjourCallLog()
        let phase = makeOfflinePhase(services: services, calls: calls)
        let context = ScanContext(
            hosts: [],
            subnetFilter: { _ in false },
            localIP: nil,
            requiredInterfaceType: .wifi
        )
        let accumulator = ScanAccumulator()
        let collector = BonjourProgressCollector()

        await phase.execute(context: context, accumulator: accumulator) { progress in
            await collector.append(progress)
        }

        #expect(await calls.resolves.count == 1)
        let values = await collector.values
        #expect(values.first == 0.0)
        #expect(values.last == 1.0)
        #expect(values.count >= 2)
    }

    // MARK: - Stop provider is called on completion

    @Test("stopProvider is called when phase completes")
    func stopProviderCalledOnCompletion() async {
        let stopCalled = BonjourStopFlag()
        let phase = makeOfflinePhase(services: [], stopProvider: { await stopCalled.mark() }, calls: BonjourCallLog())
        let context = ScanContext(
            hosts: [],
            subnetFilter: { _ in true },
            localIP: nil,
            requiredInterfaceType: .wifi
        )
        let accumulator = ScanAccumulator()

        await phase.execute(context: context, accumulator: accumulator) { _ in }

        #expect(await stopCalled.wasCalled)
    }

    @Test("stopProvider is nil by default and does not crash")
    func nilStopProviderDoesNotCrash() async {
        let phase = makeOfflinePhase(services: [], calls: BonjourCallLog())
        let context = ScanContext(
            hosts: [],
            subnetFilter: { _ in true },
            localIP: nil,
            requiredInterfaceType: .wifi
        )
        let accumulator = ScanAccumulator()

        // Should not crash even with nil stopProvider
        await phase.execute(context: context, accumulator: accumulator) { _ in }

        #expect(await accumulator.isEmpty)
    }

    // MARK: - Large number of services capped at maxResolves

    @Test("execute handles many services without crashing")
    func executeHandlesManyServices() async {
        // Generate 150 services (exceeds maxResolves of 100)
        let services = (0..<150).map { i in
            BonjourServiceInfo(name: "Device-\(i)", type: "_http._tcp.", domain: "local.")
        }
        let calls = BonjourCallLog()
        let phase = makeOfflinePhase(services: services, calls: calls)
        let context = ScanContext(
            hosts: [],
            subnetFilter: { _ in false },
            localIP: nil,
            requiredInterfaceType: .wifi
        )
        let accumulator = ScanAccumulator()

        await phase.execute(context: context, accumulator: accumulator) { _ in }

        #expect(await calls.resolves.count == 100, "resolves are capped at maxResolves")
        #expect(await accumulator.isEmpty)
    }

}

/// Stubs all DNS-SD stages. A test can replace any one of them to hold or reject a reply.
func makeOfflinePhase(
    services: [BonjourServiceInfo],
    stopProvider: (@Sendable () async -> Void)? = nil,
    calls: BonjourCallLog = BonjourCallLog(),
    resolver: BonjourScanPhase.Resolver? = nil,
    addressResolver: (@Sendable (String) async -> [String])? = nil,
    deviceInfoQuery: (@Sendable (String) async -> String?)? = nil,
    timing: BonjourScanPhase.Timing = .init()
) -> BonjourScanPhase {
    let resolve: BonjourScanPhase.Resolver = resolver ?? { service in
        BonjourResolution(hostTarget: service.name.lowercased() + ".local.", port: 80)
    }
    let lookup: @Sendable (String) async -> [String] = addressResolver ?? { _ in ["198.51.100.7"] }
    let query: @Sendable (String) async -> String? = deviceInfoQuery ?? { _ in nil }
    return BonjourScanPhase(
        serviceProvider: { services },
        stopProvider: stopProvider,
        resolver: { service in
            await calls.resolved(service.name + "|" + service.type)
            return await resolve(service)
        },
        addressResolver: { host in
            await calls.lookedUp(host)
            return await lookup(host)
        },
        deviceInfoQuery: { name in
            await calls.queried(name)
            return await query(name)
        },
        timing: timing
    )
}

// MARK: - Test helpers

private actor BonjourProgressCollector {
    private var _values: [Double] = []
    func append(_ progress: Double) { _values.append(progress) }
    var values: [Double] { _values }
}

private actor BonjourStopFlag {
    private var _called = false
    func mark() { _called = true }
    var wasCalled: Bool { _called }
}

/// What the stubbed DNS-SD steps were asked, in call order.
actor BonjourCallLog {
    private(set) var resolves: [String] = []
    private(set) var lookups: [String] = []
    private(set) var queries: [String] = []
    func resolved(_ key: String) { resolves.append(key) }
    func lookedUp(_ host: String) { lookups.append(host) }
    func queried(_ name: String) { queries.append(name) }
}
