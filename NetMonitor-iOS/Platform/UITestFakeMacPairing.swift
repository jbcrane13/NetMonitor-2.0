#if DEBUG
import Foundation
import NetMonitorCore
import NetworkScanKit
import Network
import Synchronization

/// A Mac end of the companion link for UI tests and unit tests (#590), on 127.0.0.1 only and in
/// Debug builds only. It uses the real `CompanionTLS` and `CompanionTrustGate`, opens a pairing
/// window with a known code, and stands in for the Mac's user: it confirms (or refuses) pairing
/// after a pause. Like the real Mac, it pins the phone only after the phone's "They Match".
final class FakeCompanionMac: Sendable {
    enum Confirmation: Sendable {
        case accept
        case reject
    }

    let identity = CompanionIdentity()
    let macID = UUID()
    let name: String
    let window: CompanionPairingWindow
    let gate: CompanionTrustGate
    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.netmonitor.fakemac")
    private let confirmation: Confirmation
    private let confirmDelay: Duration
    private let revealsWrongNonce: Bool
    /// Closes every connection at accept, as a Mac with full slots or a stale listener would.
    private let dropsConnections: Bool
    /// The inventory this Mac sends for `refreshDevices` (#585); with one it advertises `inventory.v1`.
    private let inventory: DeviceListPayload?
    /// Whether this Mac reads typed rules and symptoms (#586): it advertises `rules.v1` and
    /// `symptoms.v1` and answers from `modelAnswers`.
    private let answersModel: Bool
    /// How long this Mac's stand-in model takes over an identity request (#642 review): it holds
    /// its slot that long, answers `busy` to another identity request meanwhile, and sends nothing
    /// for a request the phone cancelled. Zero answers at once.
    private let identityDelay: Duration
    private let state = Mutex(State())

    /// One link's fixed facts.
    private struct LinkContext: Sendable {
        let id: UUID
        let role: CompanionLinkRole
        let session: CompanionVerifiedSession
        let nonce: Data
    }

    private struct State {
        var connections: [NWConnection] = []
        var received: [String] = []
        var connectionCount = 0
        /// Pairing links waiting for both verdicts: link → (phone pin, Mac said yes, phone said yes).
        var verdicts: [UUID: (pin: Data, mac: Bool, phone: Bool)] = [:]
        /// While the stand-in model works on an identity request.
        var identityBusyUntil: ContinuousClock.Instant?
        var cancelledRequests: Set<UUID> = []
    }

    init(
        name: String = "Test Mac",
        port: UInt16 = 0,
        code: CompanionPairingCode = .random(),
        confirmation: Confirmation = .accept,
        confirmDelay: Duration = .milliseconds(200),
        pairedPins: [Data] = [],
        revealsWrongNonce: Bool = false,
        dropsConnections: Bool = false,
        inventory: DeviceListPayload? = nil,
        answersModel: Bool = false,
        identityDelay: Duration = .zero
    ) throws {
        self.identityDelay = identityDelay
        self.inventory = inventory
        self.answersModel = answersModel
        self.name = name
        self.confirmation = confirmation
        self.confirmDelay = confirmDelay
        self.revealsWrongNonce = revealsWrongNonce
        self.dropsConnections = dropsConnections
        gate = CompanionTrustGate(paired: pairedPins)
        window = gate.openWindow(code: code)
        guard let parameters = CompanionTLS.parameters(identity: identity, acceptsPeer: { _ in true }),
              let listenPort = NWEndpoint.Port(rawValue: port) else { throw FakeMacError.noIdentity }
        parameters.includePeerToPeer = false
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: listenPort)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
    }

    enum FakeMacError: Error { case noIdentity, notReady(String) }

    /// Starts listening; returns the bound port. It returns as soon as the listener is ready, and
    /// throws as soon as it can't become ready. It waits 30 s at most because a stalled machine
    /// took longer than 5 s (#860).
    func start() async throws -> UInt16 {
        let ready = Mutex(false)
        listener.stateUpdateHandler = { state in
            if case .ready = state {
                ready.withLock { $0 = true }
            }
        }
        listener.start(queue: queue)
        let deadline = ContinuousClock.now + .seconds(30)
        waiting: while ContinuousClock.now < deadline {
            if ready.withLock({ $0 }), let port = listener.port?.rawValue {
                return port
            }
            switch listener.state {
            case .failed, .cancelled: break waiting
            default: break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        // The last sleep can end after the deadline, with the listener ready by then.
        if case .ready = listener.state, let port = listener.port?.rawValue {
            return port
        }
        throw FakeMacError.notReady("The fake Mac's listener didn't start: \(listener.state)")
    }

    func stop() {
        listener.cancel()
        state.withLock { $0.connections.forEach { $0.cancel() } }
    }

    /// The QR this Mac would show.
    func invitation(port: UInt16) -> CompanionPairingInvitation {
        CompanionPairingInvitation(
            macID: macID, macName: name, macPin: identity.pin, secret: window.secret(for: .qr), host: "127.0.0.1", port: port
        )
    }

    /// Message types received on authorised links, in order.
    var received: [String] { state.withLock { $0.received } }
    /// TCP connections accepted so far.
    var connectionCount: Int { state.withLock { $0.connectionCount } }

    // MARK: - Links

    private func accept(_ connection: NWConnection) {
        state.withLock {
            $0.connections.append(connection)
            $0.connectionCount += 1
        }
        if dropsConnections {
            connection.start(queue: queue)
            connection.forceCancel()
            return
        }
        let decoder = CompanionFrameDecoder()
        let link = UUID()
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, case .ready = state else { return }
            guard let session = CompanionTLS.sessionFacts(of: connection).verified else {
                connection.cancel()
                return
            }
            guard let role = gate.classify(session.peerPin) else {
                send(.serverHello(.refusal), on: connection)
                return
            }
            let mode: ServerHelloPayload.Mode = if case .paired = role {
                .paired
            } else {
                .pairing
            }
            let nonce = CompanionPairingProof.makeNonce()
            let commitment = mode == .pairing ? CompanionPairingProof.commitment(to: nonce) : nil
            send(.serverHello(ServerHelloPayload(macID: macID, macName: name, mode: mode, commitment: commitment)), on: connection)
            if mode == .paired {
                send(.heartbeat(heartbeat), on: connection)
            }
            receive(on: connection, decoder: decoder, context: LinkContext(id: link, role: role, session: session, nonce: nonce))
        }
        connection.start(queue: queue)
    }

    private func receive(on connection: NWConnection, decoder: CompanionFrameDecoder, context: LinkContext) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            Task {
                if let data, !data.isEmpty {
                    for message in await decoder.append(data).messages {
                        self.handle(message, on: connection, context: context)
                    }
                }
                if isComplete || error != nil {
                    connection.cancel()
                } else {
                    self.receive(on: connection, decoder: decoder, context: context)
                }
            }
        }
    }

    private func handle(_ message: CompanionMessage, on connection: NWConnection, context: LinkContext) {
        let link = context.id, role = context.role
        guard gate.isAuthorized(role, link: link) else {
            connection.cancel()
            return
        }
        switch CompanionLinkAuthorizer.decide(message, role: role) {
        case .refuse:
            connection.cancel()
        case .ignore:
            break
        case .unpair:
            state.withLock { $0.received.append(message.logName) }
            if case .paired(let pin, _) = role {
                gate.revoke(pin)
            }
            connection.cancel()
        case .dispatch:
            state.withLock { $0.received.append(message.logName) }
            if case .heartbeat = message {
                send(.heartbeat(heartbeat), on: connection)
            }
            if case .command(let command) = message, command.action == .refreshDevices, let inventory {
                send(.deviceList(inventory), on: connection)
            }
            if case .modelCancel(let cancel) = message {
                _ = state.withLock { $0.cancelledRequests.insert(cancel.requestID) }
            }
            if case .modelRequest(let request) = message, answersModel {
                answer(request, on: connection)
            }
        case .pairRequest:
            guard case .pairRequest(let request) = message,
                  let step = gate.beginPairing(
                      link: link, role: role, request: request, session: context.session, macPin: identity.pin, macNonce: context.nonce
                  ) else {
                connection.cancel()
                return
            }
            state.withLock { $0.verdicts[link] = (step.phonePin, false, false) }
            // `revealsWrongNonce` plays a Mac that breaks its commitment.
            let revealed = revealsWrongNonce ? CompanionPairingProof.makeNonce() : step.macNonce
            send(.pairChallenge(PairChallengePayload(proof: step.challenge, nonce: revealed)), on: connection)
            let confirmation = confirmation, delay = confirmDelay
            Task {
                try? await Task.sleep(for: delay)
                switch confirmation {
                case .accept:
                    self.recordVerdict(link: link, mac: true, on: connection)
                case .reject:
                    self.send(.pairResult(PairResultPayload(accepted: false, reason: "Cancelled on the Mac.")), on: connection)
                }
            }
        case .pairVerdict:
            guard case .pairResult(let verdict) = message else { return }
            state.withLock { $0.received.append("verdict:\(verdict.accepted)") }
            guard verdict.accepted else {
                connection.cancel()
                return
            }
            recordVerdict(link: link, phone: true, on: connection)
        }
    }

    /// The heartbeat this Mac sends: `inventory.v1` while it has an inventory, and the model
    /// schemas while it answers them.
    private var heartbeat: HeartbeatPayload {
        var capabilities: [String] = []
        if inventory != nil {
            capabilities.append(CompanionCapability.inventory)
        }
        if answersModel {
            capabilities += [CompanionCapability.rules, CompanionCapability.symptoms, CompanionCapability.identity]
        }
        return HeartbeatPayload(capabilities: capabilities.isEmpty ? nil : capabilities)
    }

    /// What this Mac's stand-in model reads, by the lowercased text: the real model's kind of
    /// answer, unchecked. The phone checks it as it would the real Mac's. Anything else is
    /// unsupported.
    static let modelRules: [String: RuleIntentRaw] = [
        "scan web ports on the printer": RuleIntentRaw(kind: "portScan", device: "printer", portPreset: "web")
    ]
    static let modelSymptoms: [String: SymptomIntentRaw] = [
        "the wifi is weak in the bedroom": SymptomIntentRaw(kind: "weakWiFi", room: "bedroom")
    ]

    /// What this Mac's stand-in model suggests for any device: a printer from a maker no fixture
    /// uses, the real model's kind of answer, unchecked.
    static let modelIdentity = IdentityRaw(deviceType: "printer", maker: "Brother", model: "HL-L2350DW", confidence: "high")

    static func modelAnswer(to request: ModelRequestPayload) -> ModelResponsePayload {
        let key = request.input?.text?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        switch request.input {
        case .rules?:
            return ModelResponsePayload(requestID: request.requestID, output: .rules(modelRules[key] ?? RuleIntentRaw(kind: "unsupported")))
        case .symptoms?:
            return ModelResponsePayload(
                requestID: request.requestID, output: .symptoms(modelSymptoms[key] ?? SymptomIntentRaw(kind: "unsupported"))
            )
        case .identity?:
            return ModelResponsePayload(requestID: request.requestID, output: .identity(modelIdentity))
        case nil:
            return ModelResponsePayload(requestID: request.requestID, schema: request.schema, failure: .refused)
        }
    }

    /// Answers a model request: at once, or, for identity with `identityDelay`, after holding its
    /// slot that long (another identity request meanwhile is busy, a cancelled one gets nothing).
    private func answer(_ request: ModelRequestPayload, on connection: NWConnection) {
        guard case .identity? = request.input, identityDelay > .zero else {
            send(.modelResponse(Self.modelAnswer(to: request)), on: connection)
            return
        }
        let now = ContinuousClock.now
        let delay = identityDelay
        let busy = state.withLock { state in
            if let until = state.identityBusyUntil, now < until {
                return true
            }
            state.identityBusyUntil = now + delay
            return false
        }
        guard !busy else {
            send(.modelResponse(ModelResponsePayload(requestID: request.requestID, schema: request.schema, failure: .busy)), on: connection)
            return
        }
        Task {
            try? await Task.sleep(for: delay)
            let cancelled = self.state.withLock { $0.cancelledRequests.contains(request.requestID) }
            if !cancelled {
                self.send(.modelResponse(Self.modelAnswer(to: request)), on: connection)
            }
        }
    }

    /// Pins the phone once both the stand-in user and the phone have said yes.
    private func recordVerdict(link: UUID, mac: Bool = false, phone: Bool = false, on connection: NWConnection) {
        let complete: Data? = state.withLock { state in
            guard var entry = state.verdicts[link] else { return nil }
            entry.mac = entry.mac || mac
            entry.phone = entry.phone || phone
            state.verdicts[link] = entry
            guard entry.mac, entry.phone else { return nil }
            state.verdicts[link] = nil
            return entry.pin
        }
        if let pin = complete {
            gate.trust(pin)
            send(.pairResult(PairResultPayload(accepted: true)), on: connection)
        }
    }

    private func send(_ message: CompanionMessage, on connection: NWConnection) {
        guard let data = try? message.encodeLengthPrefixed() else { return }
        connection.send(content: data, completion: .contentProcessed { _ in })
    }
}

/// The pairing UI tests' seam (#590), Debug builds only: with `--uitesting --fake-mac-pairing`,
/// Bonjour is replaced by one fake Mac on loopback whose typed code is `UITEST_PAIRING_CODE`.
@MainActor
enum UITestFakeMacPairing {
    /// The phone's Keychain stand-in for every `--uitesting` launch.
    static let store = InMemoryCompanionSecretStore()
    /// The defaults suite for `--uitesting` launches (the pending-forget mark).
    static let defaultsSuite = "netmonitor.uitest.companion"

    static let port: UInt16 = 48849

    private static let fake: FakeCompanionMac? = {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("--uitesting"), arguments.contains("--fake-mac-pairing") else { return nil }
        let code = ProcessInfo.processInfo.environment["UITEST_PAIRING_CODE"].flatMap(CompanionPairingCode.init(typed:)) ?? .random()
        let environment = ProcessInfo.processInfo.environment
        let inventory = environment["UITEST_FAKE_MAC_INVENTORY"] == "1" ? inventoryFixture : nil
        guard let fake = try? FakeCompanionMac(
            port: port, code: code, confirmDelay: .seconds(3), inventory: inventory,
            answersModel: environment["UITEST_FAKE_MAC_MODEL"] == "1",
            identityDelay: .seconds(Int(environment["UITEST_FAKE_MAC_IDENTITY_DELAY"] ?? "") ?? 0)
        ) else { return nil }
        Task { _ = try? await fake.start() }
        return fake
    }()

    /// The inventory the fake Mac sends with `UITEST_FAKE_MAC_INVENTORY=1` (#585), for the phone's
    /// current network: uitest-device-0 (the UI-test scan's 192.168.1.10, by MAC), which the Mac
    /// last saw 20 minutes ago and has offline while the phone finds it, so a frozen Mac state
    /// would show; uitest-device-2 (192.168.1.12), which missed the Mac's latest scan but is inside
    /// its grace, so the Mac shows it online; and a doorbell only the Mac knows. The other scanned
    /// devices are the phone's.
    static let macOnlyDoorbellIP = "192.168.1.60"

    private static var inventoryFixture: DeviceListPayload {
        let local = CurrentNetwork.detected() ?? NetworkProfileManager().localProfile
        let subnet = local?.subnetCIDR ?? "192.168.1.0/24"
        let gateway = NetworkUtilities.detectRoutedGateway() ?? fallbackGateway
        let doorbell = DeviceIdentity(maker: IdentityValue("Acme", source: .upnp), model: IdentityValue("Doorbell 2", source: .upnp))
        return DeviceListPayload(
            devices: [
                DeviceInfo(
                    ipAddress: "192.168.1.10", macAddress: "AA:BB:CC:DD:EE:00", hostname: "uitest-device-0", isOnline: false,
                    isDeviceOnline: false, lastSeenAge: 1200, lastChangedAge: 1800
                ),
                DeviceInfo(
                    ipAddress: "192.168.1.12", macAddress: "AA:BB:CC:DD:EE:02", hostname: "uitest-device-2", isOnline: false,
                    isDeviceOnline: true, lastSeenAge: 360
                ),
                DeviceInfo(
                    ipAddress: macOnlyDoorbellIP, macAddress: "", hostname: "uitest-mac-doorbell", deviceType: "iot",
                    isOnline: true, isDeviceOnline: true, lastSeenAge: 120, lastChangedAge: 3600, identity: InventoryIdentity(doorbell)
                )
            ],
            network: InventoryNetwork(subnet: subnet, gatewayIP: gateway, name: "UITest Network", scanAge: 60)
        )
    }

    /// Whether the fake Mac is in use.
    static var isActive: Bool { fake != nil }

    /// The fake Mac leaves: it stops listening and closes every link, as a Mac that went to sleep
    /// or left the network would. UI tests press Settings ▸ "Fake Mac leaves" (#585).
    static func leave() {
        fake?.stop()
    }

    /// Stand-ins for what a UI test can't have (#585): the UI-test scan's network stands for the
    /// phone's current one, and the fake Mac on loopback for a Mac on the Wi-Fi link. Without the
    /// fake devices or the fake Mac, `phone` and `link` are returned as they are.
    static func standIns(phone: PhoneNetwork?, link: CompanionLinkPath?) -> (PhoneNetwork?, CompanionLinkPath?) {
        guard UITestBootstrap.isUITesting, let phone else { return (phone, link) }
        var standIn = phone
        if UITestFakeDeviceFeed.isEnabled {
            let local = phone.profile
            standIn = PhoneNetwork(
                profile: NetworkProfile(
                    id: UITestBootstrap.networkProfileID, interfaceName: local.interfaceName, ipAddress: local.ipAddress,
                    network: local.network, connectionType: local.connectionType, name: local.name, gatewayIP: local.gatewayIP,
                    subnet: local.subnet, isLocal: true, discoveryMethod: .auto
                ),
                gatewayIP: phone.gatewayIP ?? fallbackGateway
            )
        }
        guard isActive else { return (standIn, link) }
        return (
            standIn,
            CompanionLinkPath(remoteAddress: phone.profile.ipAddress, interface: .wifi, interfaceName: phone.profile.interfaceName)
        )
    }

    /// The gateway both the fake Mac and the phone use when the simulator's route can't be read.
    static let fallbackGateway = "192.0.2.1"

    /// The fake Mac as the browser would list it.
    static var discovered: (mac: DiscoveredMac, endpoint: NWEndpoint)? {
        guard let fake, let port = NWEndpoint.Port(rawValue: port) else { return nil }
        let mac = DiscoveredMac(id: "fake-mac", name: fake.name, macID: fake.macID, protocolVersion: CompanionMessage.currentProtocolVersion)
        return (mac, .hostPort(host: .ipv4(.loopback), port: port))
    }

    /// What the fake Mac's QR holds, for the scan stand-in (the simulator has no camera).
    static var invitation: CompanionPairingInvitation? {
        fake?.invitation(port: port)
    }
}
#endif
