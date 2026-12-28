import AppKit
import NetMonitorCore
import NetworkScanKit
import SwiftData
import SwiftUI
import Testing
@testable import NetMonitor_macOS

/// Editing a device while the store can't be read is an ordinary failure, not the end of the app
/// (#1013). Each test breaks the store, fails a read, then does what the user does.
@Suite("Device edits while the store can't be read (#1013)", .serialized, .timeLimit(.minutes(2)))
@MainActor
struct DeviceEditStoreReadTests {
    @Test func doneOnTheMacPageSaysTheChangeWasNotSaved() async throws {
        let store = try FileStore()
        let device = LocalDevice(ipAddress: "192.0.2.50", macAddress: "02:00:00:00:00:50")
        try store.add(device)
        let page = HostedWindow()
        HostedWindow.readTextAsAccessibility(true)
        defer {
            page.close()
            HostedWindow.readTextAsAccessibility(false)
        }
        page.show(Self.proPage(device).modelContainer(store.container))

        try await Self.startEditing(page, typing: "Renamed")
        try store.breakIt()
        Self.press("deviceDetail_button_edit", on: page)

        try await HostedWindow.waitUntil("the page says the change wasn't saved") {
            page.dialogTexts.contains("Couldn't Save the Changes")
        }

        // Readable again: the same edit saves.
        try store.restore()
        #expect(try store.saved(device).customName == nil)
        #expect(page.pressInDialog("OK"))
        try await HostedWindow.waitUntil("the alert is gone") { page.window.attachedSheet == nil }
        try await Self.startEditing(page, typing: "Renamed")
        Self.press("deviceDetail_button_edit", on: page)
        try await HostedWindow.waitUntil("the name is saved") { (try? store.saved(device).customName) == "Renamed" }
    }

    @Test func notesForASecondInterfaceAreNotSaved() throws {
        let store = try FileStore()
        let primary = LocalDevice(ipAddress: "192.0.2.51", macAddress: "02:00:00:00:00:51", notes: "Ethernet")
        let member = LocalDevice(ipAddress: "192.0.2.52", macAddress: "02:00:00:00:00:52", notes: "Wi-Fi")
        let group = UUID()
        for row in [primary, member] {
            row.deviceGroupID = group
            row.groupPrimaryID = primary.id
            try store.add(row)
        }
        let device = try #require(DeviceGroups.project([primary, member]).first)
        let edits = DeviceDetailEdits(name: "Renamed", notes: "Ethernet", type: .storage, memberNotes: [member.id: "Changed"])

        try store.breakIt()
        #expect(throws: (any Error).self) {
            try edits.commit(to: primary, device: device, in: store.context)
        }

        try store.restore()
        #expect(try store.saved(primary).customName == nil)
        #expect(try store.saved(member).notes == "Wi-Fi")
    }

    @Test func acceptLeavesTheDeviceAndTheSuggestionAsTheyWere() async throws {
        let suggested = try await Suggested(DeviceSuggestion(deviceType: .printer, maker: "Acme", model: "Box 1", confidence: .medium))
        defer { suggested.close() }
        try suggested.store.breakIt()

        suggested.coordinator.acceptSuggestion(for: suggested.device)

        try suggested.store.restore()
        try suggested.expectUntouched()
    }

    @Test func dismissingASuggestedMakerLeavesTheDeviceAndTheSuggestionAsTheyWere() async throws {
        let suggested = try await Suggested(DeviceSuggestion(maker: "Acme", model: "Box 1", confidence: .medium))
        defer { suggested.close() }
        try suggested.store.breakIt()

        suggested.coordinator.dismissSuggestion(for: suggested.device)

        try suggested.store.restore()
        try suggested.expectUntouched()
    }

    /// A suggested type is kept outside the store, so dismissing it needs no read.
    @Test func dismissingASuggestedTypeStillWorks() async throws {
        let suggested = try await Suggested(DeviceSuggestion(deviceType: .printer, confidence: .medium))
        defer { suggested.close() }
        #expect(suggested.coordinator.suggestedType(for: suggested.device) == .printer)
        try suggested.store.breakIt()

        suggested.coordinator.dismissSuggestion(for: suggested.device)

        #expect(suggested.coordinator.suggestedType(for: suggested.device) == nil)
        try suggested.store.restore()
        #expect(!suggested.coordinator.isShowingSuggestion(suggested.device))
    }

    // MARK: - The page

    /// The Pro page with its probes answering nothing, and no coordinator, so they write nothing.
    private static func proPage(_ device: LocalDevice) -> ProDeviceDetailView {
        var view = ProDeviceDetailView(device: device, makeBonjourScanner: { SilentBrowser() })
        view.measureLatency = { _ in
            ShellPingResult(transmitted: 3, received: 0, packetLoss: 100, minLatency: 0, avgLatency: 0, maxLatency: 0, stddevLatency: 0)
        }
        view.lookupHostname = { _ in nil }
        view.lookupMaker = { _ in nil }
        view.scanPorts = { _ in [] }
        return view
    }

    private static func press(_ identifier: String, on page: HostedWindow) {
        _ = page.element(identifier)?.perform(NSSelectorFromString("accessibilityPerformPress"))
    }

    /// Presses Edit and types `name` over the device's name.
    private static func startEditing(_ page: HostedWindow, typing name: String) async throws {
        func nameField(_ view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.placeholderString == "Device Name" {
                return field
            }
            return view.subviews.lazy.compactMap(nameField).first
        }
        func field() -> NSTextField? { page.window.contentView.flatMap(nameField) }
        try await HostedWindow.waitUntil("the Edit button is shown") { page.element("deviceDetail_button_edit") != nil }
        press("deviceDetail_button_edit", on: page)
        try await HostedWindow.waitUntil("the name can be edited") { field() != nil }
        let shown = try #require(field())
        #expect(page.window.makeFirstResponder(shown))
        let editor = try #require(shown.currentEditor() as? NSTextView)
        editor.insertText(name, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
    }
}

// MARK: - Fixtures

/// A store in a file, which the test can make unreadable and put back.
@MainActor
private final class FileStore {
    let container: ModelContainer
    var context: ModelContext { container.mainContext }
    private var files: UnreadableStore

    init() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "DeviceEdit-\(UUID().uuidString).store")
        let schema = Schema([NetworkTarget.self, TargetMeasurement.self, SessionRecord.self, LocalDevice.self])
        container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none))
        HostedPageStores.keep(container)
        files = UnreadableStore(at: url)
    }

    func add(_ device: LocalDevice) throws {
        context.insert(device)
        try context.save()
    }

    /// Makes the store unreadable and fails one read, as the app has by the time the user edits.
    func breakIt() throws {
        try files.damage()
        #expect(throws: (any Error).self, "the store must not read, or the test proves nothing") {
            try context.fetch(FetchDescriptor<LocalDevice>())
        }
    }

    func restore() throws {
        try files.restore()
    }

    /// The row as the store holds it: a second context doesn't see what is only pending in the page's.
    func saved(_ device: LocalDevice) throws -> LocalDevice {
        let id = device.id
        return try #require(try ModelContext(container).fetch(FetchDescriptor<LocalDevice>(predicate: #Predicate { $0.id == id })).first)
    }
}

/// A saved device the model has made `suggestion` about, after a scan.
@MainActor
private final class Suggested {
    let store: FileStore
    let coordinator: DeviceDiscoveryCoordinator
    let device: LocalDevice
    private let suite = "DeviceEditStoreRead.\(UUID().uuidString)"
    private let identity: DeviceIdentity
    private let type: DeviceType

    init(_ suggestion: DeviceSuggestion) async throws {
        let defaults = try #require(UserDefaults(suiteName: suite))
        let local = NetworkProfile(
            id: UUID(), interfaceName: "en0", ipAddress: "192.168.1.10",
            network: NetworkUtilities.IPv4Network(
                networkAddress: 0xC0A80100, broadcastAddress: 0xC0A801FF, interfaceAddress: 0xC0A80101, netmask: 0xFFFFFF00
            ),
            connectionType: .wifi, name: "Home", gatewayIP: "192.168.1.1", subnet: "192.168.1.0/24", isLocal: true, discoveryMethod: .auto
        )
        store = try FileStore()
        device = LocalDevice(ipAddress: "192.168.1.17", macAddress: "", hostname: "box-17.lan", networkProfileID: local.id)
        try store.add(device)
        coordinator = DeviceDiscoveryCoordinator(
            modelContext: store.context,
            bonjourScanner: BonjourDiscoveryService(),
            networkProfileManager: NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [local] }),
            pipelineFactory: { _ in ScanPipeline(steps: []) },
            suggester: DeviceSuggester(
                service: MockInsightService(suggestion: suggestion), store: DeviceSuggestionStore(defaults: defaults)
            ),
            scanHistory: .forTesting(),
            dispatcher: DeviceEventDispatcher(),
            joinClock: .forTests
        )
        coordinator.startScan()
        try await HostedWindow.waitUntil("the scan finishes") { !coordinator.isScanning }
        await coordinator.suggestionTask?.value
        try #require(coordinator.isShowingSuggestion(device))
        identity = device.identity
        type = device.deviceType
    }

    /// The stored row is as it was, and the suggestion still waits for an answer.
    func expectUntouched() throws {
        let row = try store.saved(device)
        #expect(row.identity == identity)
        #expect(row.deviceType == type)
        #expect(coordinator.isShowingSuggestion(device))
    }

    func close() {
        UserDefaults().removePersistentDomain(forName: suite)
    }
}

@MainActor
private final class SilentBrowser: BonjourDiscoveryServiceProtocol {
    let isBrowseUsable = true
    let discoveredServices: [BonjourService] = []
    private(set) var isDiscovering = false
    func discoveryStream(serviceType: String?) -> AsyncStream<BonjourService> { AsyncStream { $0.finish() } }
    func browsersStarted() async -> Bool { false }
    func stopDiscovery() {}
    func startDiscovery(serviceType: String?) {}
    func resolveService(_ service: BonjourService) async -> BonjourService? { nil }
}
