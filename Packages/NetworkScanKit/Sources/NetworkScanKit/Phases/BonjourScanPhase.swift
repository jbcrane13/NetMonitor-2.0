import Foundation
import Network
import Synchronization

/// Discovers devices via Bonjour/mDNS service browsing.
///
/// Because `BonjourDiscoveryService` lives in the main app, this phase accepts
/// a closure that provides discovered services as ``BonjourServiceInfo`` values.
/// The phase handles service-to-IP resolution internally.
///
/// Uses adaptive early exit: instead of waiting a fixed duration, polls for new
/// services and exits when no new services arrive for `stableExitThreshold`.
///
/// Services resolve through DNS-SD (``DNSSDResolver``), which opens no connection to the
/// device (#386). Models from TXT records (``BonjourTXT``) are attached to the device, and
/// a TXT-only `_device-info._tcp` model reaches the device through the shared service name.
public struct BonjourScanPhase: ScanPhase, Sendable {
    /// Resolves one service to its host, port and TXT record.
    public typealias Resolver = @Sendable (BonjourServiceInfo) async -> BonjourResolution?

    public let id: ScanPhaseID = .bonjour
    public let displayName = "Bonjour discovery…"
    public let weight: Double = 0.13

    /// Returns Bonjour services discovered so far.
    let serviceProvider: @Sendable () async -> [BonjourServiceInfo]

    /// Called after resolution to stop the Bonjour browser (optional).
    let stopProvider: (@Sendable () async -> Void)?

    /// Maximum time to wait for mDNS responses before resolving.
    private let discoveryWaitDuration: Duration = .seconds(6)

    /// Exit early when no new services arrive within this threshold.
    private let stableExitThreshold: Duration = .milliseconds(1500)

    private let maxResolves: Int = 100
    private let maxResolveConcurrency: Int = 8
    private let maxDeviceInfoConcurrency: Int = 32

    struct Timing: Sendable {
        var workBudget: Duration = .seconds(25)
        var now: @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
        var sleep: @Sendable (ContinuousClock.Instant) async throws -> Void = { instant in
            try await ContinuousClock().sleep(until: instant)
        }
    }

    private let timing: Timing
    let resolver: Resolver
    let addressResolver: @Sendable (String) async -> [String]
    let deviceInfoQuery: @Sendable (String) async -> String?

    public init(
        serviceProvider: @escaping @Sendable () async -> [BonjourServiceInfo],
        stopProvider: (@Sendable () async -> Void)? = nil,
        resolver: @escaping Resolver = { await DNSSDResolver.resolve($0) }
    ) {
        self.init(
            serviceProvider: serviceProvider,
            stopProvider: stopProvider,
            resolver: resolver,
            addressResolver: { await DNSSDResolver.ipv4Addresses(host: $0) },
            deviceInfoQuery: { await DNSSDResolver.deviceInfoModel(serviceName: $0) }
        )
    }

    /// Test seam: also replaces the host-name → IPv4 lookup and the `_device-info` query.
    init(
        serviceProvider: @escaping @Sendable () async -> [BonjourServiceInfo],
        stopProvider: (@Sendable () async -> Void)?,
        resolver: @escaping Resolver,
        addressResolver: @escaping @Sendable (String) async -> [String],
        deviceInfoQuery: @escaping @Sendable (String) async -> String?,
        timing: Timing = Timing()
    ) {
        self.serviceProvider = serviceProvider
        self.stopProvider = stopProvider
        self.resolver = resolver
        self.addressResolver = addressResolver
        self.deviceInfoQuery = deviceInfoQuery
        self.timing = timing
    }

    public func execute(
        context: ScanContext,
        accumulator: ScanAccumulator,
        onProgress: @Sendable (Double) async -> Void
    ) async {
        guard !Task.isCancelled else { return }
        // Includes browsing, leaving headroom to publish before the engine cancels the phase.
        let cutoff = timing.now() + timing.workBudget
        let updates = AsyncStream<Double>.makeStream(bufferingPolicy: .bufferingNewest(1))
        // Deliver progress in order, but let DNS work and publication proceed while a callback is suspended.
        async let delivery: Void = Self.deliverProgress(updates.stream, to: onProgress)
        await discover(context: context, accumulator: accumulator, cutoff: cutoff, progress: updates.continuation)
        await stopProvider?()
        if !Task.isCancelled { updates.continuation.yield(1.0) }
        updates.continuation.finish()
        await delivery
    }

    private static func deliverProgress(_ updates: AsyncStream<Double>, to onProgress: @Sendable (Double) async -> Void) async {
        guard !Task.isCancelled else { return }
        await onProgress(0.0)
        for await progress in updates {
            guard !Task.isCancelled else { return }
            await onProgress(progress)
        }
    }

    private func discover(
        context: ScanContext,
        accumulator: ScanAccumulator,
        cutoff: ContinuousClock.Instant,
        progress: AsyncStream<Double>.Continuation
    ) async {
        guard await waitForServices() else { return }

        progress.yield(0.3)

        // Get discovered services
        let allServices = await serviceProvider()
        let unique = deduplicateServices(allServices)
        let modelsByName = Self.modelsByServiceName(unique)
        // `_device-info._tcp` is TXT-only (no SRV record), so there is nothing to resolve;
        // its model reaches the device through `modelsByName`.
        let capped = Array(Self.resolutionOrder(unique).prefix(maxResolves))
        guard !capped.isEmpty else { return }

        // Resolve services to IPs and merge
        let total = capped.count
        var resolved = 0
        let devices = Mutex((items: [DiscoveredDevice](), firstCount: 0))
        let deadline = cutoff + .seconds(5)
        // Repeat tier 1: the accumulator keeps the first name and the last equal-ranked model and maker.
        let snapshot: @Sendable () -> [DiscoveredDevice] = { devices.withLock { $0.items + $0.items.prefix($0.firstCount) } }
        async let _: Void = publishCheckpoint(cutoff, from: snapshot, to: accumulator)

        // Several services usually share one host name, so look each host up once. The
        // cache's lookups belong to this scan: cancelled when it is, and when it ends.
        let addressCache = HostAddressCache(lookup: self.addressResolver)
        let addressResolver: @Sendable (String) async -> [String] = { await addressCache.addresses(for: $0) }
        await withTaskCancellationHandler {
            await resolveAll(
                capped,
                modelsByName: modelsByName,
                subnetFilter: context.subnetFilter,
                cutoff: deadline,
                addressResolver: addressResolver
            ) { found, firstTier in
                resolved += 1
                devices.withLock {
                    let index = firstTier ? $0.firstCount : $0.items.count
                    $0.items.insert(contentsOf: found, at: index)
                    if firstTier { $0.firstCount += found.count }
                }
                if timing.now() >= cutoff { await accumulator.upsertAnsweredDevices(snapshot) }
                progress.yield(0.3 + 0.6 * Double(resolved) / Double(total))
            }
        } onCancel: {
            addressCache.cancelAll()
        }
        addressCache.cancelAll()

        guard !Task.isCancelled else { return }

        // Devices with no model from a browsed TXT record: ask for the `_device-info._tcp`
        // TXT record by name, once per name, all at once (DNS-SD queries, no connections).
        let namesNeedingModel = devices.withLock { Set($0.items.filter { $0.modelName == nil }.compactMap(\.hostname)) }
        let pendingModels = namesNeedingModel.lazy.prefix { _ in timing.now() < deadline }
        await forEachBounded(pendingModels, limit: maxDeviceInfoConcurrency, operation: { name in
            let model = await AsyncDeadline.run(until: deadline, now: timing.now, sleep: timing.sleep) {
                await deviceInfoQuery(name)
            }
            return (name, model.flatMap { $0 })
        }, onResult: { name, model in
            guard let model else { return }
            devices.withLock { buffer in
                for index in buffer.items.indices where buffer.items[index].hostname == name && buffer.items[index].modelName == nil {
                    let device = buffer.items[index]
                    var identity = device.identity
                    identity.model = IdentityValue(model, source: .bonjour)
                    identity.maker = identity.maker ?? IdentityValue(BonjourTXT.vendor(txt: [:], model: model), source: .bonjour)
                    buffer.items[index] = device.withIdentity(identity)
                }
            }
            if timing.now() >= cutoff { await accumulator.upsertAnsweredDevices(snapshot) }
        })

        await accumulator.upsertAnsweredDevices(snapshot)
    }

    private func publishCheckpoint(
        _ cutoff: ContinuousClock.Instant, from snapshot: @Sendable () -> [DiscoveredDevice], to accumulator: ScanAccumulator
    ) async {
        try? await timing.sleep(cutoff)
        await accumulator.upsertAnsweredDevices(snapshot)
    }

    /// Adaptive Bonjour collection: polls for services and returns once no new ones arrived for
    /// `stableExitThreshold` (after at least 2 s) or `discoveryWaitDuration` passed. False when
    /// cancelled.
    private func waitForServices() async -> Bool {
        let startInstant = timing.now()
        var lastNewServiceInstant = startInstant
        var lastServiceCount = 0
        let pollInterval: Duration = .milliseconds(500)

        while true {
            try? await timing.sleep(timing.now() + pollInterval)
            guard !Task.isCancelled else { return false }

            let elapsed = timing.now() - startInstant
            if elapsed >= discoveryWaitDuration {
                break
            }

            let services = await serviceProvider()
            let currentCount = services.count { !Self.isTXTOnly($0) }
            if currentCount > lastServiceCount {
                lastServiceCount = currentCount
                lastNewServiceInstant = timing.now()
            } else if elapsed >= .seconds(2),
                      timing.now() - lastNewServiceInstant >= stableExitThreshold {
                // No new services for stableExitThreshold after at least 2s total
                break
            }
        }
        return true
    }

    static func resolutionOrder(_ services: [BonjourServiceInfo]) -> [BonjourServiceInfo] {
        let eligible = services.filter { !isTXTOnly($0) }
        return eligible.filter { BonjourTXT.isTier1($0.type) } + eligible.filter { !BonjourTXT.isTier1($0.type) }
    }

    private func resolveAll(
        _ services: [BonjourServiceInfo],
        modelsByName: [String: String],
        subnetFilter: @escaping @Sendable (String) -> Bool,
        cutoff: ContinuousClock.Instant,
        addressResolver: @escaping @Sendable (String) async -> [String],
        onResult: ([DiscoveredDevice], Bool) async -> Void
    ) async {
        let pending = services.lazy.prefix { _ in timing.now() < cutoff }
        await forEachBounded(pending, limit: maxResolveConcurrency, operation: { service in
            // A timed-out callback cannot touch the phase's buffered results.
            let found = await AsyncDeadline.run(until: cutoff, now: timing.now, sleep: timing.sleep) {
                await Self.makeBonjourDevices(
                    from: service,
                    modelsByName: modelsByName,
                    subnetFilter: subnetFilter,
                    resolver: resolver,
                    addressResolver: addressResolver
                )
            }
            return (found, BonjourTXT.isTier1(service.type))
        }, onResult: { found, firstTier in
            // An expired lookup did not complete. A completed lookup may still return no devices.
            if let found {
                await onResult(found, firstTier)
            }
        })
    }

    // MARK: - Resolution helpers

    /// One device per in-subnet address the service's host resolves to (a Mac on Ethernet and
    /// Wi-Fi answers on both), each with the host as a ``HostClaim`` when it is an mDNS name (#594).
    static func makeBonjourDevices(
        from service: BonjourServiceInfo,
        modelsByName: [String: String],
        subnetFilter: @Sendable (String) -> Bool,
        resolver: Resolver,
        addressResolver: @Sendable (String) async -> [String]
    ) async -> [DiscoveredDevice] {
        guard !Task.isCancelled, let resolution = await resolver(service), !Task.isCancelled else { return [] }

        let host = resolution.hostTarget
        let normalizedHost = host.split(separator: "%", maxSplits: 1).first.map(String.init) ?? host
        let candidateIPs: [String]
        if let ip = cleanedIPv4Address(normalizedHost) {
            candidateIPs = [ip]
        } else {
            candidateIPs = await addressResolver(normalizedHost)
        }

        var seen = Set<String>()
        let matchedIPs = candidateIPs.filter { subnetFilter($0) && seen.insert($0).inserted }
        guard !matchedIPs.isEmpty else { return [] }
        let claimedHost = BonjourHostName.normalized(normalizedHost)

        let model = BonjourTXT.model(serviceType: service.type, txt: service.txtRecord)
            ?? BonjourTXT.model(serviceType: service.type, txt: resolution.txtRecord)
            ?? modelsByName[service.name]
        let maker = BonjourTXT.vendor(txt: service.txtRecord.merging(resolution.txtRecord) { browse, _ in browse },
                                      model: model)

        return matchedIPs.map { address in
            DiscoveredDevice(
                ipAddress: address,
                hostname: service.name,
                vendor: nil,
                macAddress: nil,
                latency: nil,
                discoveredAt: Date(),
                source: .bonjour,
                identity: DeviceIdentity(
                    maker: IdentityValue(maker, source: .bonjour),
                    model: IdentityValue(model, source: .bonjour)
                ),
                bonjourClaims: claimedHost.map { [HostClaim(host: $0, service: service.name, address: address)] } ?? []
            )
        }
    }

    /// Models named by any service's TXT record, keyed by service name. Apple devices
    /// publish `_device-info._tcp` under the same name as their other services.
    static func modelsByServiceName(_ services: [BonjourServiceInfo]) -> [String: String] {
        var models: [String: String] = [:]
        for service in services {
            guard let model = BonjourTXT.model(serviceType: service.type, txt: service.txtRecord) else { continue }
            // `_device-info._tcp` is the most specific source, so it wins over the others.
            if models[service.name] == nil || isTXTOnly(service) {
                models[service.name] = model
            }
        }
        return models
    }

    static func isTXTOnly(_ service: BonjourServiceInfo) -> Bool {
        BonjourTXT.normalizedType(service.type) == "_device-info._tcp"
    }

    // MARK: - Deduplication

    private func deduplicateServices(_ services: [BonjourServiceInfo]) -> [BonjourServiceInfo] {
        var unique: [BonjourServiceInfo] = []
        unique.reserveCapacity(min(services.count, maxResolves))

        var seen: Set<String> = []
        for service in services {
            let key = "\(service.name)|\(service.type)|\(service.domain)"
            if seen.insert(key).inserted {
                unique.append(service)
            }
        }

        return unique
    }
}

/// Per-scan memo of host name → IPv4 addresses; concurrent callers for the same host share
/// one lookup. ``cancelAll()`` cancels lookups still running (their DNS-SD refs are then
/// released) and is safe to call from a cancellation handler.
private final class HostAddressCache: @unchecked Sendable {
    private let lookup: @Sendable (String) async -> [String]
    private let lock = NSLock()
    private var tasks: [String: Task<[String], Never>] = [:] // guarded by `lock`
    private var isCancelled = false // guarded by `lock`

    init(lookup: @escaping @Sendable (String) async -> [String]) {
        self.lookup = lookup
    }

    func addresses(for host: String) async -> [String] {
        let lookup = self.lookup
        let task: Task<[String], Never>? = lock.withLock {
            guard !isCancelled else { return nil }
            if let existing = tasks[host] {
                return existing
            }
            let created = Task { await lookup(host) }
            tasks[host] = created
            return created
        }
        return await task?.value ?? []
    }

    func cancelAll() {
        let running = lock.withLock {
            isCancelled = true
            defer { tasks = [:] }
            return Array(tasks.values)
        }
        running.forEach { $0.cancel() }
    }
}
