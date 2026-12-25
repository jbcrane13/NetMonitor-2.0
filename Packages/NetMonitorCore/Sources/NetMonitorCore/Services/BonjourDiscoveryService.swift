import Foundation
import Network
import NetworkScanKit
import os

@MainActor
@Observable
public final class BonjourDiscoveryService: BonjourDiscoveryServiceProtocol {
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.blakemiller.netmonitor", category: "BonjourDiscoveryService")
    public private(set) var discoveredServices: [BonjourService] = []
    public private(set) var isDiscovering: Bool = false

    // MARK: - Private state

    typealias BrowserStart = @MainActor (String, @escaping @MainActor (BonjourService) -> Void) -> Void
    typealias Tier2Schedule = @MainActor (Duration, @escaping @MainActor @Sendable () -> Void) -> Task<Void, Never>
    private let browserStart: BrowserStart?
    private let scheduleTier2: Tier2Schedule

    public init() {
        browserStart = nil
        scheduleTier2 = Self.scheduleLaterTypes
    }

    init(browserStart: @escaping BrowserStart, scheduleTier2: @escaping Tier2Schedule) {
        self.browserStart = browserStart
        self.scheduleTier2 = scheduleTier2
    }

    private var browsers: [NWBrowser] = []
    private let queue = DispatchQueue(label: "com.netmonitor.bonjour")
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

    /// Tier 2: the remaining types start after 0.5 s so quiet scans can see them (ADR-006).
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

    /// Stops the browse `generation` names; does nothing once a newer one has started. For callers
    /// that share this browser (#842).
    public func stopDiscovery(generation: UInt64) {
        guard generation == self.generation else { return }
        tearDown()
    }

    // MARK: - Private: browsing

    private func startBrowsing(serviceType: String?, generation gen: UInt64) {
        if let type = serviceType {
            addBrowser(for: type, generation: gen)
        } else {
            // Tier 1: browse highest-yield types immediately
            for type in Self.tier1ServiceTypes {
                addBrowser(for: type, generation: gen)
            }

            tier2Task = scheduleTier2(.milliseconds(500)) { [weak self] in
                guard !Task.isCancelled, let self, self.generation == gen else { return }
                for type in Self.tier2ServiceTypes {
                    self.addBrowser(for: type, generation: gen)
                }
            }

            // Auto-finish after 30 seconds so the stream never hangs indefinitely.
            timeoutTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled, let self, self.generation == gen else { return }
                self.finishStream()
            }
        }
    }

    private static func scheduleLaterTypes(
        after delay: Duration,
        start: @escaping @MainActor @Sendable () -> Void
    ) -> Task<Void, Never> {
        Task {
            try? await Task.sleep(for: delay)
            start()
        }
    }

    private func addBrowser(for type: String, generation gen: UInt64) {
        if let browserStart {
            browserStart(type) { [weak self] service in
                guard let self, self.generation == gen else { return }
                self.addService(service)
            }
            return
        }
        // With TXT records, so device models (#386) arrive with the browse results.
        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: type, domain: "local.")
        let parameters = NWParameters()
        parameters.includePeerToPeer = true

        let browser = NWBrowser(for: descriptor, using: parameters)

        browser.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state {
                Task { @MainActor [weak self] in
                    guard let self, self.generation == gen else { return }
                    Self.logger.error("Browser failed for \(type): \(error)")
                }
            }
        }

        browser.browseResultsChangedHandler = { [weak self] _, changes in
            Task { @MainActor [weak self] in
                guard let self, self.generation == gen else { return }
                self.handleChanges(changes)
            }
        }

        browser.start(queue: queue)
        browsers.append(browser)
    }

    // MARK: - Private: teardown

    /// Full cleanup: cancel browsers, finish the stream, reset state.
    /// Safe to call multiple times.
    private func tearDown() {
        tier2Task?.cancel()
        tier2Task = nil
        timeoutTask?.cancel()
        timeoutTask = nil

        for browser in browsers {
            browser.cancel()
        }
        browsers.removeAll()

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

    private func handleChanges(_ changes: Set<NWBrowser.Result.Change>) {
        for change in changes {
            switch change {
            case .added(let result):
                if case let .service(name, type, domain, _) = result.endpoint {
                    let service = BonjourService(
                        name: name,
                        type: type,
                        domain: domain,
                        txtRecords: Self.txtRecords(of: result)
                    )
                    addService(service)
                }
            case .changed(_, let result, _):
                // TXT records can arrive or change after the service was first seen.
                if case let .service(name, type, domain, _) = result.endpoint,
                   let index = discoveredServices.firstIndex(where: { $0.name == name && $0.type == type }) {
                    discoveredServices[index] = BonjourService(
                        name: name,
                        type: type,
                        domain: domain,
                        txtRecords: Self.txtRecords(of: result)
                    )
                }
            case .removed(let result):
                if case let .service(name, type, _, _) = result.endpoint {
                    discoveredServices.removeAll { $0.name == name && $0.type == type }
                }
            default:
                break
            }
        }
    }

    private func addService(_ service: BonjourService) {
        guard !discoveredServices.contains(where: { $0.name == service.name && $0.type == service.type }) else { return }
        discoveredServices.append(service)
        serviceContinuation?.yield(service)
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
