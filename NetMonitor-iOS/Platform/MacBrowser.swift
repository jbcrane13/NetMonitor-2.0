import Foundation
import NetMonitorCore
import Network
import os

/// Finds Macs advertising the companion service over Bonjour, with what their TXT record says
/// (#590). `MacConnectionService` owns one and reads endpoints from it.
@MainActor @Observable final class MacBrowser {
    private(set) var discoveredMacs: [DiscoveredMac] = []
    private(set) var isBrowsing = false
    /// Told when the Bonjour browser fails.
    var onFailure: ((String) -> Void)?
    /// Told once a browser's callback has been handled or ignored: tests wait for it.
    var onCallback: (() -> Void)?

    /// Maps DiscoveredMac.id → NWEndpoint for connection lookups
    private var endpoints: [String: NWEndpoint] = [:]
    private let queue = DispatchQueue(label: "com.netmonitor.macbrowser", qos: .userInitiated)
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.blakemiller.netmonitor", category: "MacBrowser")
    /// What starts and cancels the Bonjour browser. Unit tests replace it, so they don't browse the real network.
    private let makeBrowser: @MainActor (NWBrowser) -> any BonjourBrowsing
    /// Starts and cancels browsers off the main actor: a start waits on the system's Bonjour service (#887).
    private let lifecycle = BrowseLifecycle()
    private var browse: BrowseHandle?
    /// Counts stops, so a replaced or stopped browser's callbacks are ignored.
    private var generation = 0

    init(makeBrowser: @escaping @MainActor (NWBrowser) -> any BonjourBrowsing = { $0 }) {
        self.makeBrowser = makeBrowser
    }

    func start() {
        stop()
        isBrowsing = true
        discoveredMacs = []
        #if DEBUG
        if let fake = UITestFakeMacPairing.discovered {
            discoveredMacs = [fake.mac]
            endpoints = [fake.mac.id: fake.endpoint]
            return
        }
        // Without the fake Mac a UI test finds none: it never searches the real network (#1056).
        if ProcessInfo.processInfo.arguments.contains("--uitesting") {
            isBrowsing = false
            return
        }
        #endif

        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: CompanionLink.serviceType, domain: nil)
        let parameters = NWParameters()
        parameters.includePeerToPeer = true
        let newBrowser = NWBrowser(for: descriptor, using: parameters)
        let generation = generation

        newBrowser.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                defer { self?.onCallback?() }
                guard let self, self.generation == generation else { return }
                switch state {
                case .ready:
                    Self.logger.info("NWBrowser ready — scanning for \(CompanionLink.serviceType, privacy: .public)")
                case .failed(let error):
                    Self.logger.error("NWBrowser failed: \(error, privacy: .public)")
                    self.isBrowsing = false
                    self.onFailure?("Bonjour browser failed: \(error.localizedDescription)")
                case .cancelled:
                    Self.logger.info("NWBrowser cancelled")
                    self.isBrowsing = false
                case .waiting(let error):
                    Self.logger.warning("NWBrowser waiting: \(error, privacy: .public)")
                default:
                    break
                }
            }
        }
        newBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor [weak self] in
                defer { self?.onCallback?() }
                guard let self, self.generation == generation else { return }
                self.handle(results)
            }
        }
        let made = makeBrowser(newBrowser)
        let handle = BrowseHandle(BrowseSession(lifecycle: lifecycle))
        handle.session.start([CompanionLink.serviceType], results: queue, make: { _ in made }, then: {})
        browse = handle
    }

    func stop() {
        generation += 1
        browse = nil
        isBrowsing = false
    }

    func endpoint(for mac: DiscoveredMac) -> NWEndpoint? {
        endpoints[mac.id]
    }

    /// The endpoint of the listed Mac with this ID, if any.
    func endpoint(forMacID macID: UUID) -> NWEndpoint? {
        discoveredMacs.first { $0.macID == macID }.flatMap { endpoints[$0.id] }
    }

    /// A Mac at `endpoint`, as if Bonjour had found it.
    func add(_ mac: DiscoveredMac, endpoint: NWEndpoint) {
        discoveredMacs.append(mac)
        endpoints[mac.id] = endpoint
    }

    private func handle(_ results: Set<NWBrowser.Result>) {
        var macs: [DiscoveredMac] = []
        var found: [String: NWEndpoint] = [:]
        for result in results {
            if case let .service(name, _, _, _) = result.endpoint {
                let id = "\(name)-\(result.endpoint.debugDescription)"
                var macID: UUID?
                var version: Int?
                if case .bonjour(let txt) = result.metadata {
                    (macID, version) = CompanionServiceTXT.read(txt)
                }
                macs.append(DiscoveredMac(id: id, name: name, macID: macID, protocolVersion: version))
                found[id] = result.endpoint
            }
        }
        endpoints = found
        discoveredMacs = macs
    }
}
