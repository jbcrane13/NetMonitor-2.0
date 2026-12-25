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
    private let replies: [Reply]
    private(set) var startedTypes: [String] = []

    init(replies: [Reply] = []) {
        self.replies = replies
        instant = Mutex(start)
    }

    func makeService() -> BonjourDiscoveryService {
        BonjourDiscoveryService(browserStart: startBrowser, scheduleTier2: schedule)
    }

    func advance(to offset: Duration) async {
        await advance(to: start + offset)
    }

    func runQuietPhase() async -> (devices: [DiscoveredDevice], duration: Duration, browsedServices: [BonjourService]) {
        let service = makeService()
        _ = service.discoveryStream()
        defer { service.stopDiscovery() }
        let phase = BonjourScanPhase(
            serviceProvider: {
                await service.discoveredServices.map {
                    BonjourServiceInfo(name: $0.name, type: $0.type, domain: $0.domain, txtRecord: $0.txtRecords)
                }
            },
            stopProvider: { await service.stopDiscovery() },
            resolver: { [workstationIP] _ in BonjourResolution(hostTarget: workstationIP, port: 9) },
            addressResolver: { _ in [] },
            deviceInfoQuery: { _ in nil },
            timing: .init(now: { self.instant.withLock { $0 } }, sleep: { try await self.sleepUntilPoll($0) })
        )
        let accumulator = ScanAccumulator()
        let context = ScanContext(hosts: [], subnetFilter: { [workstationIP] in $0 == workstationIP }, localIP: nil)
        await phase.execute(context: context, accumulator: accumulator) { _ in }
        let devices = await accumulator.snapshot()
        return (devices, instant.withLock { $0 - start }, service.discoveredServices)
    }

    private func startBrowser(type: String, deliver: @escaping @MainActor (BonjourService) -> Void) {
        startedTypes.append(type)
        if replies.contains(where: { $0.type == type }) {
            deliveries[type] = deliver
        }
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
        if let batch, batch.due <= deadline {
            self.batch = nil
            instant.withLock { $0 = batch.due }
            batch.gate.finish()
            await batch.task.value
        }
        instant.withLock { $0 = deadline }
        for reply in replies where start + reply.at <= deadline {
            deliveries.removeValue(forKey: reply.type)?(
                BonjourService(name: "Tier2 Fixture", type: reply.type + ".", domain: "local.", txtRecords: reply.txt)
            )
        }
    }
}
