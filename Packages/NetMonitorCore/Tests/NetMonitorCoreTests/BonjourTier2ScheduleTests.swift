import Synchronization
import Testing
@testable import NetMonitorCore
@testable import NetworkScanKit

@Suite("Quiet Bonjour tier scheduling")
@MainActor
struct BonjourTier2ScheduleTests {
    @Test("A quiet scan finds a workstation advertised only by the later tier")
    func quietBrowseFindsTier2OnlyWorkstation() async {
        let fixture = ScheduledBonjourFixture(replies: [.init(type: "_workstation._tcp", at: .seconds(1))])
        let result = await fixture.runQuietPhase()
        #expect(result.devices.map(\.ipAddress) == [fixture.workstationIP], "The quiet browse stopped at +\(result.duration).")
        #expect(fixture.startedTypes.contains("_workstation._tcp"))
    }

    @Test("The later browser batch starts at half a second in an uncancelled browse")
    func laterBrowsersStartAtHalfSecond() async {
        let fixture = ScheduledBonjourFixture(replies: [.init(type: "_workstation._tcp", at: .milliseconds(499))])
        let service = fixture.makeService()
        service.startDiscovery()
        defer { service.stopDiscovery() }

        await fixture.advance(to: .milliseconds(499))
        #expect(fixture.startedTypes.count == 6)
        await fixture.advance(to: .milliseconds(500))
        let laterStarts = Array(fixture.browserStartTimes.dropFirst(6))
        #expect(laterStarts == Array(repeating: .milliseconds(500), count: 12))
        #expect(service.discoveredServices.isEmpty, "A reply from before its browser started must not be replayed.")
    }

    @Test("Later service types cannot crowd a first-tier SMB device out of the resolve cap")
    func laterServicesDoNotCrowdOutFirstTier() async {
        let smbIP = "198.51.100.200"
        let firstTier = (1...99).map { index in
            ScheduledBonjourFixture.Reply(
                type: "_http._tcp", at: .milliseconds(500), name: "Web \(index)", address: "198.51.100.\(index)"
            )
        }
        let fixture = ScheduledBonjourFixture(replies: firstTier + [
            .init(type: "_printer._tcp", at: .milliseconds(750), name: "Printer 1", address: "198.51.100.100"),
            .init(type: "_printer._tcp", at: .milliseconds(750), name: "Printer 2", address: "198.51.100.101"),
            .init(type: "_smb._tcp", at: .seconds(1), name: "SMB only", address: smbIP),
        ])
        let result = await fixture.runQuietPhase()
        #expect(result.browsedServices.count == 102)
        #expect(result.browsedServices.suffix(3).map(\.name) == ["Printer 1", "Printer 2", "SMB only"])
        #expect(result.devices.count == 100)
        #expect(result.devices.contains(where: { $0.ipAddress == smbIP }), "The SMB-only service was browsed, but skipped at the cap.")
    }

    @Test("SMB supplies the name even when the printer resolves first")
    func firstTierNameWinsAfterPrinterCompletion() async throws {
        let address = "198.51.100.200"
        let fixture = ScheduledBonjourFixture(replies: [
            .init(type: "_printer._tcp", at: .milliseconds(750), name: "Printer", address: address),
            .init(type: "_smb._tcp", at: .seconds(1), name: "SMB", address: address),
        ])
        let result = await fixture.runQuietPhase(holdingLookup: "SMB")
        try #require(result.devices.count == 1)
        #expect(result.lookupCompletions == ["Printer", "SMB"])
        #expect(result.devices.first?.hostname == "SMB")
    }

    @Test("AirPlay supplies the model and maker in either completion order", arguments: ["AirPlay", "Cast"])
    func firstTierIdentityWins(regardlessOfWhichLookupFinishesLast held: String) async throws {
        let fixture = mediaFixture(airPlayTXT: ["model": "AppleTV14,1", "manufacturer": "Apple"])
        let result = await fixture.runQuietPhase(holdingLookup: held)
        let device = try #require(result.devices.first)
        #expect(result.lookupCompletions == (held == "AirPlay" ? ["Cast", "AirPlay"] : ["AirPlay", "Cast"]))
        #expect(device.modelName == "AppleTV14,1")
        #expect(device.identity.maker?.value == "Apple")
    }

    @Test("Cast still supplies its model when AirPlay has no model")
    func laterModelFillsMissingFirstTierModel() async throws {
        let result = await mediaFixture(airPlayTXT: [:]).runQuietPhase(holdingLookup: "AirPlay")
        let device = try #require(result.devices.first)
        #expect(device.modelName == "Chromecast")
    }

    @Test("Repeating the first-tier result leaves one claim per host")
    func replayKeepsBonjourClaimsUnique() async throws {
        let result = await mediaFixture(airPlayTXT: [:]).runQuietPhase(holdingLookup: "Cast")
        let device = try #require(result.devices.first)
        #expect(device.bonjourClaims.count == 2)
        #expect(Set(device.bonjourClaims.map(\.service)) == ["AirPlay", "Cast"])
    }

    private func mediaFixture(airPlayTXT: [String: String]) -> ScheduledBonjourFixture {
        let address = "198.51.100.200"
        return ScheduledBonjourFixture(replies: [
            .init(type: "_googlecast._tcp", at: .milliseconds(750), name: "Cast", address: address,
                  txt: ["md": "Chromecast", "manufacturer": "Google"]),
            .init(type: "_airplay._tcp", at: .seconds(1), name: "AirPlay", address: address, txt: airPlayTXT),
        ])
    }

    @Test("Below the cap, SMB is admitted ahead of an earlier printer reply")
    func tierOneHasPriorityBelowCap() {
        let services = [
            BonjourServiceInfo(name: "Printer", type: "_printer._tcp", domain: "local."),
            BonjourServiceInfo(name: "SMB", type: "_smb._tcp", domain: "local."),
        ]
        #expect(BonjourScanPhase.resolutionOrder(services).map(\.name) == ["SMB", "Printer"])
    }

    @Test("A trailing dot still identifies a first-tier service")
    func firstTierRecognizesTrailingDot() {
        let services = [
            BonjourServiceInfo(name: "Printer", type: "_printer._tcp.", domain: "local."),
            BonjourServiceInfo(name: "SMB", type: "_smb._tcp.", domain: "local."),
        ]
        #expect(BonjourScanPhase.resolutionOrder(services).map(\.name) == ["SMB", "Printer"])
    }

    @Test("Resolve admission preserves arrival order inside each tier")
    func arrivalOrderPersistsInsideTiers() {
        let services = [
            BonjourServiceInfo(name: "Z Printer", type: "_printer._tcp.", domain: "local."),
            BonjourServiceInfo(name: "Z SMB", type: "_smb._tcp.", domain: "local."),
            BonjourServiceInfo(name: "A Workstation", type: "_workstation._tcp.", domain: "local."),
            BonjourServiceInfo(name: "A AirPlay", type: "_airplay._tcp.", domain: "local."),
        ]
        #expect(BonjourScanPhase.resolutionOrder(services).map(\.name) == ["Z SMB", "A AirPlay", "Z Printer", "A Workstation"])
    }

    @Test("An empty quiet scan still finishes at two seconds")
    func emptyQuietBrowseKeepsExistingDuration() async {
        let result = await ScheduledBonjourFixture().runQuietPhase()
        #expect(result.devices.isEmpty)
        #expect(result.duration == .seconds(2))
    }

    @Test("Stopping before half a second prevents the later browser batch")
    func stopBeforeHalfSecondPreventsLaterBrowsers() async {
        let fixture = ScheduledBonjourFixture()
        let service = fixture.makeService()
        service.startDiscovery()
        let initial = fixture.startedTypes
        #expect(initial.count == 6)
        await fixture.advance(to: .milliseconds(250))
        service.stopDiscovery()
        await fixture.advance(to: .milliseconds(500))
        #expect(fixture.startedTypes == initial)
    }

    @Test("A TXT-only reply at 1.5 seconds does not extend the quiet browse")
    func txtOnlyReplyKeepsQuietDuration() async {
        let fixture = ScheduledBonjourFixture(replies: [.init(type: "_device-info._tcp", at: .milliseconds(1500))])
        let result = await fixture.runQuietPhase()
        #expect(result.browsedServices.map(\.type) == ["_device-info._tcp."])
        #expect(result.devices.isEmpty)
        #expect(result.duration == .seconds(2), "Zero devices after \(result.duration).")
    }

    @Test("An SMB device still gets its model from the separate TXT-only service")
    func txtRecordStillSuppliesModel() async {
        let fixture = ScheduledBonjourFixture(replies: [
            .init(type: "_smb._tcp", at: .milliseconds(500)),
            .init(type: "_device-info._tcp", at: .milliseconds(1500), txt: ["model": "Mac16,10"]),
        ])
        let result = await fixture.runQuietPhase()
        #expect(result.devices.map(\.ipAddress) == [fixture.workstationIP])
        #expect(result.devices.first?.modelName == "Mac16,10")
    }
}

@MainActor
private final class ScheduledBonjourFixture {
    struct Reply {
        let type: String
        let at: Duration
        var name = "Tier2 Fixture"
        var address: String?
        var txt: [String: String] = [:]
    }

    private struct ScheduledBatch {
        let due: ContinuousClock.Instant
        let gate: AsyncStream<Void>.Continuation
        let task: Task<Void, Never>
    }

    let workstationIP = "198.51.100.27"
    private let start = ContinuousClock.now
    private let instant: Mutex<ContinuousClock.Instant>
    private var batch: ScheduledBatch?
    private var deliveries: [String: @MainActor (BonjourService) -> Void] = [:]
    private var replies: ArraySlice<Reply>
    private let hosts: [String: String]
    private let hostAddresses: [String: String]
    private(set) var startedTypes: [String] = []
    private(set) var browserStartTimes: [Duration] = []

    init(replies: [Reply] = []) {
        self.replies = ArraySlice(replies.sorted { $0.at < $1.at })
        let records = replies.enumerated().compactMap { index, reply in
            reply.address.map { (name: reply.name, host: "fixture-\(index).local.", address: $0) }
        }
        hosts = Dictionary(uniqueKeysWithValues: records.map { ($0.name, $0.host) })
        hostAddresses = Dictionary(uniqueKeysWithValues: records.map { ($0.host, $0.address) })
        instant = Mutex(start)
    }

    func makeService() -> BonjourDiscoveryService {
        BonjourDiscoveryService(browserStart: startBrowser, scheduleTier2: schedule)
    }

    func advance(to offset: Duration) async {
        await advance(to: start + offset)
    }

    struct Outcome {
        let devices: [DiscoveredDevice]
        let duration: Duration
        let browsedServices: [BonjourService]
        let lookupCompletions: [String]
    }

    func runQuietPhase(holdingLookup held: String? = nil) async -> Outcome {
        let service = makeService()
        let released = AsyncStream<Void>.makeStream()
        let completed = Mutex<[String]>([])
        _ = service.discoveryStream()
        defer { service.stopDiscovery() }
        let phase = BonjourScanPhase(
            serviceProvider: {
                await service.discoveredServices.map {
                    BonjourServiceInfo(name: $0.name, type: $0.type, domain: $0.domain, txtRecord: $0.txtRecords)
                }
            },
            stopProvider: { await service.stopDiscovery() },
            resolver: { [hosts, workstationIP] service in
                if service.name == held {
                    for await _ in released.stream {}
                }
                completed.withLock { $0.append(service.name) }
                return BonjourResolution(hostTarget: hosts[service.name] ?? workstationIP, port: 9)
            },
            addressResolver: { [hostAddresses] host in hostAddresses[host].map { [$0] } ?? [] },
            deviceInfoQuery: { _ in nil },
            timing: .init(now: { self.instant.withLock { $0 } }, sleep: { try await self.sleepUntilPoll($0) })
        )
        let accumulator = ScanAccumulator()
        let subnet = Set(hostAddresses.values).union([workstationIP])
        let context = ScanContext(hosts: [], subnetFilter: { subnet.contains($0) }, localIP: nil)
        await phase.execute(context: context, accumulator: accumulator) { progress in
            // The phase has already buffered the unheld result when it sends resolve progress.
            if progress > 0.3 { released.continuation.finish() }
        }
        let devices = await accumulator.snapshot()
        return Outcome(devices: devices, duration: instant.withLock { $0 - start }, browsedServices: service.discoveredServices,
                       lookupCompletions: completed.withLock { $0 })
    }

    private func startBrowser(type: String, deliver: @escaping @MainActor (BonjourService) -> Void) {
        startedTypes.append(type)
        browserStartTimes.append(instant.withLock { $0 - start })
        deliveries[type] = deliver
    }

    private func schedule(delay: Duration, start: @escaping @MainActor @Sendable () -> Void) -> Task<Void, Never> {
        let gate = AsyncStream<Void>.makeStream()
        let task = Task {
            for await _ in gate.stream {}
            start()
        }
        batch = ScheduledBatch(due: instant.withLock { $0 + delay }, gate: gate.continuation, task: task)
        return task
    }

    private func sleepUntilPoll(_ deadline: ContinuousClock.Instant) async throws {
        if deadline > start + .seconds(6) {
            // Resolver and checkpoint deadlines stay parked until their owner cancels them.
            let timer = AsyncStream<Void>.makeStream()
            defer { timer.continuation.finish() }
            for await _ in timer.stream {}
            try Task.checkCancellation()
            return
        }
        await advance(to: deadline)
        try Task.checkCancellation()
    }

    private func advance(to deadline: ContinuousClock.Instant) async {
        while let reply = replies.first, start + reply.at <= deadline {
            let replyTime = start + reply.at
            await startBatchIfDue(by: replyTime)
            instant.withLock { $0 = replyTime }
            _ = replies.popFirst()
            deliveries[reply.type]?(
                BonjourService(name: reply.name, type: reply.type + ".", domain: "local.", txtRecords: reply.txt)
            )
        }
        await startBatchIfDue(by: deadline)
        instant.withLock { $0 = deadline }
    }

    private func startBatchIfDue(by deadline: ContinuousClock.Instant) async {
        guard let batch, batch.due <= deadline else { return }
        self.batch = nil
        instant.withLock { $0 = batch.due }
        batch.gate.finish()
        await batch.task.value
    }
}
