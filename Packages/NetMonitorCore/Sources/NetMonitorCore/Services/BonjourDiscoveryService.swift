import Foundation
import Network
import NetworkScanKit
import os

/// One browser as the service drives it: an `NWBrowser` in the app.
public protocol BonjourBrowsing: Sendable {
    func start(queue: DispatchQueue)
    func cancel()
}

extension NWBrowser: BonjourBrowsing {}

/// What a browser reports about one service.
struct BonjourChange: Sendable {
    enum Kind: Sendable { case added, changed, removed, ready, unready }
    let kind: Kind
    let name: String
    let type: String
    var domain = "local."
    var txtRecords: [String: String] = [:]
}

/// Makes the browser for a service type; it reports what it finds to the closure.
typealias BonjourBrowserMaker = @Sendable (String, @escaping @Sendable ([BonjourChange]) -> Void) -> any BonjourBrowsing

@MainActor
@Observable
public final class BonjourDiscoveryService: BonjourDiscoveryServiceProtocol {
    nonisolated private static let logger =
        Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.blakemiller.netmonitor", category: "BonjourDiscoveryService")
    public private(set) var discoveredServices: [BonjourService] = []
    public private(set) var isDiscovering: Bool = false
    /// Whether a browser is ready now, or was when the browse stopped. False: nothing found means nothing (#897).
    public var isBrowseUsable: Bool { !readyTypes.isEmpty }
    private var readyTypes: Set<String> = []

    // MARK: - Private state

    public convenience init() {
        self.init(makeBrowser: Self.networkBrowser)
    }

    init(makeBrowser: @escaping BonjourBrowserMaker, startCap: Duration = .seconds(10), tier2Delay: Duration = .seconds(3)) {
        self.makeBrowser = makeBrowser
        self.startCap = startCap
        self.tier2Delay = tier2Delay
    }

    private let makeBrowser: BonjourBrowserMaker
    private let startCap: Duration
    private let tier2Delay: Duration
    private var browse: BrowseHandle?
    private var isUp: Bool? = false
    private var startWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private let queue = DispatchQueue(label: "com.netmonitor.bonjour")
    private let controlQueue = DispatchQueue(label: "com.netmonitor.bonjour.control")
    private var serviceContinuation: AsyncStream<BonjourService>.Continuation?

    /// Monotonically increasing generation ID to prevent stale callbacks
    /// from prior discovery sessions from polluting the current one. Read right after starting a
    /// browse, it names that browse for ``stopDiscovery(generation:)``.
    public private(set) var generation: UInt64 = 0

    /// Tier 1: highest-yield service types — browsed immediately.
    private static let tier1ServiceTypes = [
        "_http._tcp",
        "_https._tcp",
        "_smb._tcp",
        "_ssh._tcp",
        "_airplay._tcp",
        "_raop._tcp",
    ]

    /// Tier 2: remaining types — browsed after a short delay to reduce
    /// initial resource pressure during the critical scan window.
    private static let tier2ServiceTypes = [
        "_afpovertcp._tcp",
        "_printer._tcp",
        "_ipp._tcp",
        "_homekit._tcp",
        "_hap._tcp",
        "_companion-link._tcp",
        "_apple-mobdev2._tcp",
        "_device-info._tcp",
        "_googlecast._tcp",
        "_spotify-connect._tcp",
        "_sonos._tcp",
        "_workstation._tcp",
    ]

    // MARK: - Tasks

    private var tier2Task: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var capTask: Task<Void, Never>?

    // MARK: - Public API

    /// Returns an AsyncStream that yields newly discovered services as they are found.
    /// The stream finishes when discovery is stopped or times out (30s).
    public func discoveryStream(serviceType: String? = nil) -> AsyncStream<BonjourService> {
        // Tear down any previous session completely before starting a new one.
        tearDown()

        generation &+= 1
        let currentGen = generation

        return AsyncStream { [weak self] continuation in
            guard let self else {
                continuation.finish()
                return
            }

            self.serviceContinuation = continuation
            self.isDiscovering = true
            self.discoveredServices = []

            // NOTE: We intentionally do NOT use onTermination to call stopDiscovery().
            // That caused re-entrancy issues when starting a new stream while the old
            // one was being torn down. Instead, we rely on explicit stop/tearDown calls.

            self.startBrowsing(serviceType: serviceType, generation: currentGen)
        }
    }

    public func startDiscovery(serviceType: String? = nil) {
        tearDown()

        generation &+= 1
        isDiscovering = true
        discoveredServices = []

        startBrowsing(serviceType: serviceType, generation: generation)
    }

    public func stopDiscovery() {
        tearDown()
    }

    /// Returns once the current browse's first browsers have started (true), or it was stopped or
    /// replaced, the caller was cancelled, or 10 s passed (false). Time a browse from here (#886).
    /// A caller that overwrites saved data with what it finds MUST check the result.
    @discardableResult
    public func browsersStarted() async -> Bool {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { waiter in
                if isUp == nil, !Task.isCancelled {
                    startWaiters[id] = waiter
                } else {
                    waiter.resume(returning: isUp == true && !Task.isCancelled)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.startWaiters.removeValue(forKey: id)?.resume(returning: false) }
        }
    }

    /// Stops the browse `generation` names; does nothing once a newer one has started. For callers
    /// that share this browser (#842).
    public func stopDiscovery(generation: UInt64) {
        guard generation == self.generation else { return }
        tearDown()
    }

    // MARK: - Private: browsing

    private func startBrowsing(serviceType: String?, generation gen: UInt64) {
        browse = BrowseHandle(BrowseSession(control: controlQueue))
        isUp = nil
        readyTypes = []
        capTask = Task { [weak self, startCap] in
            try? await Task.sleep(for: startCap)
            guard !Task.isCancelled, let self, self.generation == gen, self.isUp == nil else { return }
            self.releaseStartWaiters()
        }
        // Tier 1: the highest-yield types first. The timers count from when they're up.
        start(serviceType.map { [$0] } ?? Self.tier1ServiceTypes, generation: gen) { service in
            service.releaseStartWaiters(up: true)
            if serviceType == nil {
                service.startTimers(generation: gen)
            }
        }
    }

    private func startTimers(generation gen: UInt64) {
        // Tier 2: browse remaining types after 3-second delay
        tier2Task = Task { [weak self, tier2Delay] in
            try? await Task.sleep(for: tier2Delay)
            guard !Task.isCancelled, let self, self.generation == gen else { return }
            self.start(Self.tier2ServiceTypes, generation: gen)
        }

        // Auto-finish after 30 seconds so the stream never hangs indefinitely.
        timeoutTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled, let self, self.generation == gen else { return }
            self.finishStream()
        }
    }

    /// Starts browsers off the main thread: a start waits on the system's Bonjour service (#886).
    private func start(
        _ types: [String], generation gen: UInt64, then: @escaping @MainActor (BonjourDiscoveryService) -> Void = { _ in }
    ) {
        let report: @Sendable ([BonjourChange]) -> Void = { [weak self] changes in
            Task { @MainActor [weak self] in
                // Cancels are queued, so a browser can still report after a stop.
                guard let self, self.generation == gen, self.browse != nil else { return }
                self.handleChanges(changes)
            }
        }
        browse?.session.start(types, results: queue, make: { [makeBrowser] in makeBrowser($0, report) }, then: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen, self.browse != nil else { return }
                then(self)
            }
        })
    }

    private func releaseStartWaiters(up: Bool = false) {
        isUp = up
        startWaiters.values.forEach { $0.resume(returning: up) }
        startWaiters = [:]
    }

    nonisolated private static let networkBrowser: BonjourBrowserMaker = { type, report in
        // With TXT records, so device models (#386) arrive with the browse results.
        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: type, domain: "local.")
        let parameters = NWParameters()
        parameters.includePeerToPeer = true

        let browser = NWBrowser(for: descriptor, using: parameters)

        browser.stateUpdateHandler = { state in
            if case .failed(let error) = state {
                logger.error("Browser failed for \(type): \(error)")
            }
            if let kind = kind(of: state) {
                report([BonjourChange(kind: kind, name: "", type: type)])
            }
        }

        browser.browseResultsChangedHandler = { _, changes in
            report(changes.compactMap(change))
        }

        return browser
    }

    // MARK: - Private: teardown

    /// Full cleanup: cancel browsers, finish the stream, reset state.
    /// Safe to call multiple times.
    private func tearDown() {
        tier2Task?.cancel()
        tier2Task = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        capTask?.cancel()
        capTask = nil

        // Releasing the handle stops its browsers, here and when the service itself goes.
        browse = nil
        releaseStartWaiters()

        finishStream()
    }

    /// Finish the continuation and mark discovery as stopped.
    /// Does NOT cancel browsers (use tearDown for full cleanup).
    private func finishStream() {
        // Grab and nil out the continuation before calling finish()
        // to prevent any re-entrancy from yielding to a finished stream.
        let cont = serviceContinuation
        serviceContinuation = nil
        cont?.finish()

        isDiscovering = false
    }

    // MARK: - Change handling

    private func handleChanges(_ changes: [BonjourChange]) {
        for change in changes {
            let name = change.name
            let type = change.type
            switch change.kind {
            case .added:
                let service = BonjourService(
                    name: name,
                    type: type,
                    domain: change.domain,
                    txtRecords: change.txtRecords
                )
                guard !discoveredServices.contains(where: { $0.name == name && $0.type == type }) else {
                    continue
                }
                discoveredServices.append(service)
                serviceContinuation?.yield(service)
            case .changed:
                // TXT records can arrive or change after the service was first seen.
                if let index = discoveredServices.firstIndex(where: { $0.name == name && $0.type == type }) {
                    discoveredServices[index] = BonjourService(
                        name: name,
                        type: type,
                        domain: change.domain,
                        txtRecords: change.txtRecords
                    )
                }
            case .removed:
                discoveredServices.removeAll { $0.name == name && $0.type == type }
            case .ready:
                readyTypes.insert(type)
            case .unready:
                readyTypes.remove(type)
            }
        }
    }

    nonisolated static func kind(of state: NWBrowser.State) -> BonjourChange.Kind? {
        switch state {
        case .ready: .ready
        case .waiting, .failed: .unready
        default: nil
        }
    }

    nonisolated private static func change(_ change: NWBrowser.Result.Change) -> BonjourChange? {
        switch change {
        case .added(let result):
            return report(.added, result)
        case .changed(_, let result, _):
            return report(.changed, result)
        case .removed(let result):
            return report(.removed, result)
        default:
            return nil
        }
    }

    nonisolated private static func report(_ kind: BonjourChange.Kind, _ result: NWBrowser.Result) -> BonjourChange? {
        guard case let .service(name, type, domain, _) = result.endpoint else { return nil }
        return BonjourChange(kind: kind, name: name, type: type, domain: domain, txtRecords: txtRecords(of: result))
    }

    /// TXT record keys (lowercased) and values from a browse result, or empty.
    nonisolated static func txtRecords(of result: NWBrowser.Result) -> [String: String] {
        guard case let .bonjour(record) = result.metadata else { return [:] }
        var txt: [String: String] = [:]
        for (key, value) in record.dictionary {
            txt[key.lowercased()] = value
        }
        return txt
    }

    // MARK: - Service resolution

    nonisolated public func resolveService(_ service: BonjourService) async -> BonjourService? {
        guard let resolvedService = await withConnectionSlot({ () async -> BonjourService? in
            let endpoint = NWEndpoint.service(
                name: service.name,
                type: service.type,
                domain: service.domain,
                interface: nil
            )

            let connection = NWConnection(to: endpoint, using: .tcp)

            let result: BonjourService? = await withNWConnection(
                connection,
                timeout: .seconds(2),
                timeoutValue: nil
            ) { state in
                switch state {
                case .ready:
                    guard let innerEndpoint = connection.currentPath?.remoteEndpoint,
                          case let .hostPort(host, port) = innerEndpoint else {
                        return .complete(nil)
                    }
                    let hostText = "\(host)"
                    let normalizedHost = Self.normalizeHostName(hostText)
                    let addresses = Self.isIPv4Address(normalizedHost) ? [normalizedHost] : []
                    let resolved = BonjourService(
                        name: service.name,
                        type: service.type,
                        domain: service.domain,
                        hostName: hostText,
                        port: Int(port.rawValue),
                        addresses: addresses
                    )
                    return .complete(resolved)
                case .failed, .cancelled:
                    return .complete(nil)
                case .waiting:
                    // Waiting means the network path isn't available yet.
                    // Don't give up immediately — let the timeout handle it.
                    return nil
                default:
                    return nil
                }
            }

            return result
        }) else { return nil }
        return resolvedService
    }

    nonisolated private static func normalizeHostName(_ host: String) -> String {
        host.split(separator: "%", maxSplits: 1).first.map(String.init) ?? host
    }

    nonisolated private static func isIPv4Address(_ value: String) -> Bool {
        let components = value.split(separator: ".")
        guard components.count == 4 else { return false }
        return components.allSatisfy { UInt8($0) != nil }
    }
}

// MARK: - BrowseSession

/// One owner's serial queue for starting and cancelling its browsers: a stop can't overtake a
/// start, and the next browse starts only after the last one was cancelled.
public struct BrowseLifecycle: Sendable {
    let queue = DispatchQueue(label: "com.netmonitor.browse.lifecycle")

    public init() {}
}

/// One browse's browsers, started and cancelled on the control queue; `browsers` is touched only
/// there. The flag is read before each start, so after a stop at most the start under way finishes,
/// and the queued cancel ends it.
public final class BrowseSession: @unchecked Sendable {
    private let control: DispatchQueue
    private let isStopped = OSAllocatedUnfairLock(initialState: false)
    private var browsers: [any BonjourBrowsing] = []

    init(control: DispatchQueue) {
        self.control = control
    }

    public convenience init(lifecycle: BrowseLifecycle) {
        self.init(control: lifecycle.queue)
    }

    public func start(
        _ types: [String], results: DispatchQueue,
        make: @escaping @Sendable (String) -> any BonjourBrowsing, then: @escaping @Sendable () -> Void
    ) {
        control.async {
            for type in types {
                let browser = make(type)
                guard !self.isStopped.withLock({ $0 }) else { return }
                browser.start(queue: results)
                self.browsers.append(browser)
            }
            then()
        }
    }

    func stop() {
        isStopped.withLock { $0 = true }
        control.async {
            self.browsers.forEach { $0.cancel() }
            self.browsers = []
        }
    }
}

/// Stops its session when its holder lets go of it.
public final class BrowseHandle: Sendable {
    public let session: BrowseSession

    public init(_ session: BrowseSession) {
        self.session = session
    }

    deinit {
        session.stop()
    }
}
