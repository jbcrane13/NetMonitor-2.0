import Foundation
import NetMonitorCore
import SwiftData
import Testing
@testable import NetMonitor_macOS

struct DefaultTargetsProviderTests {

    @Test func defaultTargetsCountIsSix() {
        #expect(DefaultTargetsProvider.defaultTargets.count == 6)
    }

    @Test func defaultTargetsContainGateway() {
        let names = DefaultTargetsProvider.defaultTargets.map { $0.name }
        #expect(names.contains("Gateway"))
    }

    @Test func defaultTargetsContainCloudflareDNS() {
        let hosts = DefaultTargetsProvider.defaultTargets.map { $0.host }
        #expect(hosts.contains("1.1.1.1"))
    }

    @Test func defaultTargetsContainGoogleDNS() {
        let hosts = DefaultTargetsProvider.defaultTargets.map { $0.host }
        #expect(hosts.contains("8.8.8.8"))
    }

    @Test func defaultTargetsContainQuad9DNS() {
        let hosts = DefaultTargetsProvider.defaultTargets.map { $0.host }
        #expect(hosts.contains("9.9.9.9"))
    }

    @Test func defaultTargetsContainGoogleHost() {
        let hosts = DefaultTargetsProvider.defaultTargets.map { $0.host }
        #expect(hosts.contains("google.com"))
    }

    @Test func defaultTargetsContainAppleHost() {
        let hosts = DefaultTargetsProvider.defaultTargets.map { $0.host }
        #expect(hosts.contains("apple.com"))
    }

    @Test func httpsTargetsCount() {
        // google.com and apple.com are HTTPS
        let httpsTargets = DefaultTargetsProvider.defaultTargets.filter { $0.2 == .https }
        #expect(httpsTargets.count == 2)
    }

    @Test func icmpTargetsCount() {
        // Gateway + Cloudflare + Google DNS + Quad9 = 4 ICMP
        let icmpTargets = DefaultTargetsProvider.defaultTargets.filter { $0.2 == .icmp }
        #expect(icmpTargets.count == 4)
    }

    @Test func gatewayUsesICMPProtocol() {
        let gateway = DefaultTargetsProvider.defaultTargets.first { $0.name == "Gateway" }
        #expect(gateway != nil)
        #expect(gateway?.2 == .icmp)
    }

    @Test func gatewayIntervalIs30Seconds() {
        let gateway = DefaultTargetsProvider.defaultTargets.first { $0.name == "Gateway" }
        #expect(gateway?.interval == 30)
    }

    @Test func httpsTargetsHave60SecondInterval() {
        let httpsTargets = DefaultTargetsProvider.defaultTargets.filter { $0.2 == .https }
        #expect(httpsTargets.allSatisfy { $0.interval == 60 })
    }

    @Test func icmpTargetsHave30SecondInterval() {
        let icmpTargets = DefaultTargetsProvider.defaultTargets.filter { $0.2 == .icmp }
        #expect(icmpTargets.allSatisfy { $0.interval == 30 })
    }

    @Test func allTargetNamesAreNonEmpty() {
        let names = DefaultTargetsProvider.defaultTargets.map { $0.name }
        #expect(names.allSatisfy { !$0.isEmpty })
    }

    @Test func allTargetHostsAreNonEmpty() {
        let hosts = DefaultTargetsProvider.defaultTargets.map { $0.host }
        #expect(hosts.allSatisfy { !$0.isEmpty })
    }

    // MARK: - Default targets loaded correctly

    @Test func defaultTargetsContainExpectedNames() {
        let names = DefaultTargetsProvider.defaultTargets.map { $0.name }
        let expectedNames = ["Gateway", "Cloudflare DNS", "Google DNS", "Quad9 DNS", "Google", "Apple"]
        for name in expectedNames {
            #expect(names.contains(name), "Missing target: \(name)")
        }
    }

    @Test func defaultTargetsHaveUniqueNames() {
        let names = DefaultTargetsProvider.defaultTargets.map { $0.name }
        let uniqueNames = Set(names)
        #expect(uniqueNames.count == names.count, "Target names should be unique")
    }

    @Test func defaultTargetsHavePositiveIntervals() {
        for target in DefaultTargetsProvider.defaultTargets {
            #expect(target.interval > 0, "\(target.name) should have a positive check interval")
        }
    }

    @Test func gatewayTargetUsesPlaceholderHost() {
        let gateway = DefaultTargetsProvider.defaultTargets.first { $0.name == "Gateway" }
        #expect(gateway?.host == "GATEWAY_IP",
                "Gateway target should use GATEWAY_IP placeholder for runtime detection")
    }

    @Test func dnsTargetsUseIPAddresses() {
        let dnsTargets = DefaultTargetsProvider.defaultTargets.filter {
            $0.name.contains("DNS")
        }
        for target in dnsTargets {
            // All DNS targets should be IP addresses (contain dots, no alpha)
            let isIP = target.host.split(separator: ".").count == 4
            #expect(isIP, "\(target.name) host should be an IP address")
        }
    }

    @Test func httpsTargetsUseDomainNames() {
        let httpsTargets = DefaultTargetsProvider.defaultTargets.filter { $0.2 == .https }
        for target in httpsTargets {
            #expect(target.host.contains("."), "\(target.name) should use a domain name")
            // Should not be an IP address
            let parts = target.host.split(separator: ".")
            let looksLikeIP = parts.count == 4 && parts.allSatisfy { Int($0) != nil }
            #expect(!looksLikeIP, "\(target.name) HTTPS target should be a domain, not an IP")
        }
    }

    // MARK: - Fallback behavior

    @Test func defaultTargetsArrayIsNotEmpty() {
        #expect(!DefaultTargetsProvider.defaultTargets.isEmpty,
                "Default targets must not be empty for first-launch seeding")
    }

    @Test func allTargetProtocolsAreICMPOrHTTPS() {
        for target in DefaultTargetsProvider.defaultTargets {
            let proto = target.2
            #expect(proto == .icmp || proto == .https,
                    "\(target.name) should use ICMP or HTTPS protocol")
        }
    }
}

/// What is saved at a launch, after Clear and when the network changes, in the app's own store in a file (#1146).
@Suite("The targets the app starts with (#1146)", .serialized, .timeLimit(.minutes(2)))
@MainActor
struct StartingTargetsTests {
    private static let five = ["Apple", "Cloudflare DNS", "Google", "Google DNS", "Quad9 DNS"]
    nonisolated private static let older = DefaultTargetsProvider.defaultTargets.dropFirst().map { ($0.name, $0.host) }

    @Test("no targets: all six are added once, at a first launch or after an earlier version emptied the list", arguments: [false, true])
    func anEmptyListGetsAllSix(isOlder: Bool) throws {
        let store = try Store()
        if isOlder { store.defaults.set(true, forKey: "netmonitor.hasSeededDefaultTargets") }
        // A network change leaves it empty: after a Clear that failed, the list comes back at the next launch.
        for waits in [true, false] {
            store.defaults.set(waits, forKey: DefaultTargetsProvider.gatewayWaitsKey)
            try store.addMissing("192.0.2.1", gatewayOnly: true)
            #expect(try store.names().isEmpty)
            #expect(store.gatewayWaits == waits)
        }
        for router in ["192.0.2.1", "198.51.100.1"] {
            try store.addMissing(router)
            #expect(try store.names() == (Self.five + ["Gateway"]).sorted())
            #expect(try store.gateways() == ["192.0.2.1"])
            #expect(!store.gatewayWaits)
        }
    }

    @Test func gatewayWaitsForTheFirstRouterAndIsCheckedAtOnce() async throws {
        let store = try Store()
        for _ in 1 ... 2 {
            try store.addMissing(nil)
            #expect(try store.names() == Self.five)
            #expect(store.gatewayWaits)
        }
        let answers = AnsweringService()
        let session = MonitoringSession(
            modelContext: store.context, anyHTTPService: answers, anyICMPService: answers, anyTCPService: answers, defaults: store.defaults
        )
        session.startMonitoring()
        for router in ["192.0.2.1", "198.51.100.1"] {
            try store.addMissing(router, session: session, gatewayOnly: true)
            #expect(try store.gateways() == ["192.0.2.1"])
            #expect(try store.names().count == 6)
        }
        try? await HostedWindow.waitUntil("all six are checked") { session.latestResults.count == 6 }
        #expect(session.latestResults.count == 6)
        await session.stopMonitoringAndWait()
    }

    /// Nothing says where such a Mac is now, so it gets no "Gateway" (#1175). Nor does a list with the router in it.
    @Test(arguments: [
        (older, false), (older + [("Gateway", "203.0.113.1")], false), ([("NAS", "203.0.113.9")], false),
        (older + [("Home router", "192.0.2.1")], true)
    ])
    func anOlderListStaysAsItIs(list: [(String, String)], gatewayWaits: Bool) throws {
        let store = try Store(list, gatewayWaits: gatewayWaits)
        for router in ["192.0.2.1", nil, "198.51.100.1"] { try store.addMissing(router) }
        #expect(try store.names() == list.map(\.0).sorted())
        #expect(try store.gateways() == list.filter { $0.0 == "Gateway" }.map(\.1))
        #expect(!store.gatewayWaits)
    }

    @Test(arguments: [false, true])
    func aListThatCannotBeReadIsNotAnEmptyOne(gatewayWaits: Bool) throws {
        let store = try Store(Self.older + [("Gateway", "203.0.113.1")], gatewayWaits: gatewayWaits)
        try store.sql("ALTER TABLE ZNETWORKTARGET RENAME TO ZHIDDEN")
        #expect(throws: (any Error).self) { try store.addMissing("192.0.2.1") }
        #expect(store.gatewayWaits == gatewayWaits)
        #expect(store.context.insertedModelsArray.isEmpty)

        try store.sql("ALTER TABLE ZHIDDEN RENAME TO ZNETWORKTARGET")
        try store.context.save()
        #expect(try store.names().count == 6)
        #expect(try store.gateways() == ["203.0.113.1"])
    }

    /// Left in the app's context, the new targets would be saved by the next save and never be checked.
    @Test func aSaveThatFailsLeavesNothingBehind() throws {
        let store = try Store()
        store.context.insert(SessionRecord()) // Someone else's, also not saved yet.
        try store.sql("CREATE TRIGGER broken BEFORE INSERT ON ZNETWORKTARGET BEGIN SELECT 1 FROM missing; END")
        #expect(throws: (any Error).self) { try store.addMissing(nil) }
        #expect(store.context.insertedModelsArray.map { $0 is SessionRecord } == [true])
        #expect(!store.gatewayWaits)

        try store.sql("DROP TRIGGER broken")
        try store.context.save()
        #expect(try store.names().isEmpty)
        try store.addMissing("192.0.2.1")
        #expect(try store.names().count == 6)
    }

    @Test("only the router of a wired, Wi-Fi or hotspot network counts, never a VPN's", arguments: [
        ("192.0.2.1", ["en0": "192.0.2.1", "utun4": "203.0.113.1"], "192.0.2.1"),
        ("203.0.113.1", ["utun4": "203.0.113.1"], nil),
        ("203.0.113.1", ["en0": "192.0.2.1", "utun4": "203.0.113.1"], nil),
        ("198.51.100.1", ["en0": "192.0.2.1", "en7": "198.51.100.1"], "198.51.100.1"),
        ("198.51.100.1", ["bridge100": "198.51.100.1"], "198.51.100.1"),
        (nil, [:], nil)
    ] as [(String?, [String: String], String?)])
    func whichRouter(routed: String?, routers: [String: String], expected: String?) {
        let networks = (routers.keys + ["en5"]).map(madeUpNetwork) // en5 is up too, without a router.
        let own = DefaultTargetsProvider.currentRouters(routerOf: { routers[$0] }, networks: networks)
        #expect(DefaultTargetsProvider.currentRouter(routed: routed, routers: own) == expected)
    }
}

func madeUpNetwork(on interface: String) -> NetworkProfile {
    let network = NetworkUtilities.IPv4Network(
        networkAddress: 0xC000_0200, broadcastAddress: 0xC000_02FF, interfaceAddress: 0xC000_020A, netmask: ~255
    )
    return NetworkProfile(interfaceName: interface, ipAddress: "192.0.2.10", network: network, connectionType: .wifi, displayName: "Home")
}

/// The stores' own folder. A store stays open until the process ends, so the next run deletes this one's.
private let storeFolder: URL = {
    let folder = FileManager.default.temporaryDirectory.appending(path: "NetMonitorTests-StartingTargets", directoryHint: .isDirectory)
    try? FileManager.default.removeItem(at: folder)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}()

/// The app's store in a file of its own, and settings that never touch the disk.
@MainActor
private final class Store {
    let defaults = InMemoryDefaults(suiteName: "nm-tests-unused") ?? InMemoryDefaults()
    var context: ModelContext { container.mainContext }
    var gatewayWaits: Bool { defaults.object(forKey: DefaultTargetsProvider.gatewayWaitsKey) as? Bool ?? false }
    private let container: ModelContainer
    private let url = storeFolder.appending(path: "\(UUID().uuidString).store")

    init(_ targets: [(String, String)] = [], gatewayWaits: Bool = false) throws {
        let launch = try MacPersistence.makeOutcome(storeURL: url, inMemory: false)
        try #require(!launch.isDegraded)
        container = launch.store
        for (name, host) in targets { context.insert(NetworkTarget(name: name, host: host, targetProtocol: .icmp)) }
        try context.save()
        if gatewayWaits { defaults.set(true, forKey: DefaultTargetsProvider.gatewayWaitsKey) }
    }

    func addMissing(_ router: String?, session: MonitoringSession? = nil, gatewayOnly: Bool = false) throws {
        try DefaultTargetsProvider.addMissing(to: context, session: session, gatewayOnly: gatewayOnly, defaults: defaults) { router }
    }

    /// What is saved, as another context reads it.
    func names() throws -> [String] { try saved().map(\.name).sorted() }
    func gateways() throws -> [String] { try saved().filter { $0.name == "Gateway" }.map(\.host) }
    private func saved() throws -> [NetworkTarget] { try ModelContext(container).fetch(FetchDescriptor<NetworkTarget>()) }

    func sql(_ statement: String) throws {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/sqlite3")
        process.arguments = [url.path, statement]
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }
}
