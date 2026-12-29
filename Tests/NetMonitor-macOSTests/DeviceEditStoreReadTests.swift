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
        let store = try FileStore(hostsAPage: true)
        defer { store.close() }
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
        defer { store.close() }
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

    /// A refused edit rolls nothing back: work waiting to be saved, such as a reading, stays.
    @Test func aRefusedEditKeepsAnUnrelatedPendingChange() throws {
        let store = try FileStore()
        defer { store.close() }
        let device = LocalDevice(ipAddress: "192.0.2.54", macAddress: "02:00:00:00:00:54")
        try store.add(device)
        let projection = try #require(DeviceGroups.project([device]).first)
        let edits = DeviceDetailEdits(name: "Renamed", notes: "", type: .storage, memberNotes: [:])
        let pending = TargetMeasurement(latency: 1, isReachable: true)
        store.context.insert(pending)

        try store.breakIt()
        #expect(throws: (any Error).self) {
            try edits.commit(to: device, device: projection, in: store.context)
        }

        #expect(store.context.insertedModelsArray.contains { $0.persistentModelID == pending.persistentModelID })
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
        #expect(suggested.records.record(for: suggested.device.id)?.dismissed == true)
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

/// The stores' own folder, so the sweep below never meets anyone else's files.
private let storeFolder = FileManager.default.temporaryDirectory.appending(path: "NetMonitorTests-DeviceEdit", directoryHint: .isDirectory)

/// Deletes the stores that earlier test processes left. A test can't delete its own: SwiftData keeps
/// a store open for as long as the process runs, and SQLite calls deleting an open one an API violation.
private let removeOldStores: Void = {
    let folder = storeFolder.path(percentEncoded: false)
    let storeName = /DeviceEdit-([0-9]+)-[0-9A-F-]{36}\.store(-wal|-shm)?/
    for name in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] {
        // Signal 0 only asks whether the process is there; ESRCH alone says it isn't.
        if let match = name.wholeMatch(of: storeName), let owner = pid_t(match.1), kill(owner, 0) == -1, errno == ESRCH {
            unlink(storeFolder.appending(path: name).path(percentEncoded: false)) // Removes a file, never a folder.
        }
    }
}()

/// A store in a file, which the test can make unreadable and put back.
@MainActor
private final class FileStore {
    let container: ModelContainer
    var context: ModelContext { container.mainContext }
    private var files: UnreadableStore

    /// A hosted page can outlive its test, so only its container is kept.
    init(hostsAPage: Bool = false) throws {
        removeOldStores
        try FileManager.default.createDirectory(at: storeFolder, withIntermediateDirectories: true)
        let url = storeFolder.appending(path: "DeviceEdit-\(getpid())-\(UUID().uuidString).store")
        let schema = Schema([NetworkTarget.self, TargetMeasurement.self, SessionRecord.self, LocalDevice.self])
        container = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none))
        if hostsAPage {
            HostedPageStores.keep(container)
        }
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

    /// Puts the bytes back for whatever still has the store open.
    func close() {
        try? files.restore()
    }

    /// The row as the store holds it: a second context doesn't see what is only pending in the page's.
    func saved(_ device: LocalDevice) throws -> LocalDevice {
        let id = device.id
        return try #require(try ModelContext(container).fetch(FetchDescriptor<LocalDevice>(predicate: #Predicate { $0.id == id })).first)
    }
}

/// A saved device the model has made `suggestion` about.
@MainActor
private final class Suggested {
    let store: FileStore
    let coordinator: DeviceDiscoveryCoordinator
    let records: DeviceSuggestionStore
    let device: LocalDevice
    private let suite = "DeviceEditStoreRead.\(UUID().uuidString)"
    private let identity: DeviceIdentity
    private let type: DeviceType
    private let record: DeviceSuggestionStore.Record

    init(_ suggestion: DeviceSuggestion) async throws {
        let defaults = try #require(UserDefaults(suiteName: suite))
        let network = UUID()
        store = try FileStore()
        records = DeviceSuggestionStore(defaults: defaults)
        device = LocalDevice(ipAddress: "192.0.2.53", macAddress: "", hostname: "box-53.lan", networkProfileID: network)
        try store.add(device)
        coordinator = DeviceDiscoveryCoordinator(
            modelContext: store.context,
            bonjourScanner: BonjourDiscoveryService(),
            networkProfileManager: NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [] }),
            suggester: DeviceSuggester(service: MockInsightService(suggestion: suggestion), store: records),
            scanHistory: .forTesting(),
            dispatcher: DeviceEventDispatcher(),
            joinClock: .forTests
        )
        // The pass a scan ends with, without the scan, which needs a network.
        coordinator.startSuggestions(profileID: network)
        await coordinator.suggestionTask?.value
        try #require(coordinator.isShowingSuggestion(device))
        identity = device.identity
        type = device.deviceType
        record = try #require(records.record(for: device.id))
    }

    /// The stored row and the suggestion's record are as they were: nothing was answered.
    func expectUntouched() throws {
        let row = try store.saved(device)
        #expect(row.identity == identity)
        #expect(row.deviceType == type)
        #expect(records.record(for: device.id) == record)
        #expect(coordinator.isShowingSuggestion(device))
    }

    func close() {
        store.close()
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

// MARK: - A suggestion pass (#1032)

/// The pass a scan ends with, while the store stops being readable as the model answers about the
/// second device, or refuses every save.
@Suite("Suggestion pass while the store fails (#1032)", .serialized, .timeLimit(.minutes(2)))
@MainActor
struct SuggestionPassStoreReadTests {
    @Test func thePassEndsAndKeepsWhatWasSaved() async throws {
        let pass = try Pass()
        defer { pass.close() }
        pass.service.onSecondRequest = { #expect(throws: Never.self) { try pass.store.breakIt() } }

        try await pass.run()

        #expect(pass.service.asked.count == 2, "the pass goes no further: the third device isn't asked about")
        try pass.store.restore()
        #expect(try pass.saved(hostname: pass.service.asked[0]).modelName == "Caseta Smart Bridge")
        #expect(try pass.saved(hostname: pass.service.asked[1]).modelName == nil)
    }

    @Test func aSuggestedTypeCanBeDismissedThen() async throws {
        let pass = try Pass()
        defer { pass.close() }
        let shown = try pass.addDeviceShowingAType()
        pass.service.onSecondRequest = {
            #expect(throws: Never.self) { try pass.store.breakIt() }
            pass.coordinator.dismissSuggestion(for: shown)
        }

        try await pass.run()

        #expect(pass.records.record(for: shown.id)?.dismissed == true)
        #expect(pass.coordinator.suggestedType(for: shown) == nil)
    }

    /// On a full disk reads work and every save fails: the pass still goes on, and nobody is asked twice.
    @Test func aSaveThatFailsDoesNotStopThePass() async throws {
        removeOldStores
        try FileManager.default.createDirectory(at: storeFolder, withIntermediateDirectories: true)
        let url = storeFolder.appending(path: "DeviceEdit-\(getpid())-\(UUID().uuidString).store")
        do {
            let seed = try ModelContainer(for: LocalDevice.self, configurations: ModelConfiguration(url: url, cloudKitDatabase: .none))
            for number in 1 ... 3 {
                seed.mainContext.insert(LocalDevice(ipAddress: "192.0.2.\(number)", macAddress: "", hostname: "example-bridge-\(number)"))
            }
            try seed.mainContext.save()
        }
        let container = try ModelContainer(for: LocalDevice.self, configurations: ModelConfiguration(
            url: url, allowsSave: false, cloudKitDatabase: .none
        ))
        let devices = try container.mainContext.fetch(FetchDescriptor<LocalDevice>())
        #expect(devices.count == 3)
        let suite = "SuggestionPassFailedSave.\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let service = SecondRequestService()
        let suggester = try DeviceSuggester(service: service, store: DeviceSuggestionStore(defaults: #require(UserDefaults(suiteName: suite))))

        await suggester.suggest(for: devices)
        #expect(devices.map(\.modelName) == Array(repeating: "Caseta Smart Bridge", count: 3))
        #expect(throws: (any Error).self, "the store must refuse saves, or the test proves nothing") {
            try container.mainContext.save()
        }

        await suggester.suggest(for: devices)
        #expect(service.asked.count == 3)
    }
}

/// A coordinator on a store in a file, with three devices for the model to be asked about.
@MainActor
private final class Pass {
    let store: FileStore
    let service = SecondRequestService()
    let records: DeviceSuggestionStore
    private(set) var coordinator: DeviceDiscoveryCoordinator!
    private let network = UUID()
    private let suite = "SuggestionPassStoreRead.\(UUID().uuidString)"

    init() throws {
        let defaults = try #require(UserDefaults(suiteName: suite))
        store = try FileStore()
        records = DeviceSuggestionStore(defaults: defaults)
        for number in 1 ... 3 {
            try store.add(device(number))
        }
        coordinator = DeviceDiscoveryCoordinator(
            modelContext: store.context,
            bonjourScanner: BonjourDiscoveryService(),
            networkProfileManager: NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [] }),
            suggester: DeviceSuggester(service: service, store: records),
            scanHistory: .forTesting(),
            dispatcher: DeviceEventDispatcher(),
            joinClock: .forTests
        )
    }

    private func device(_ number: Int) -> LocalDevice {
        LocalDevice(ipAddress: "192.0.2.\(60 + number)", macAddress: "", hostname: "box-\(number).lan", networkProfileID: network)
    }

    /// A device already showing a suggested type and nothing else, so the model isn't asked again.
    func addDeviceShowingAType() throws -> LocalDevice {
        let shown = device(4)
        try store.add(shown)
        records.setRecord(
            DeviceSuggestionStore.Record(
                fingerprint: DeviceEvidence(device: shown).fingerprint, suggestion: DeviceSuggestion(deviceType: .iot, confidence: .high)
            ),
            for: shown.id
        )
        try #require(coordinator.suggestedType(for: shown) == .iot)
        return shown
    }

    func run() async throws {
        coordinator.startSuggestions(profileID: network)
        await coordinator.suggestionTask?.value
        try #require(service.asked.count >= 2, "the store was never broken, so the test proves nothing")
    }

    func saved(hostname: String) throws -> LocalDevice {
        try #require(try ModelContext(store.container).fetch(FetchDescriptor<LocalDevice>()).first { $0.hostname == hostname })
    }

    func close() {
        store.close()
        UserDefaults().removePersistentDomain(forName: suite)
    }
}

/// Answers every device with a maker and model, and calls the test while asked about the second.
private final class SecondRequestService: InsightServiceProtocol, @unchecked Sendable {
    @MainActor var onSecondRequest: (@MainActor () -> Void)?
    /// The hostnames asked about, in order.
    @MainActor private(set) var asked: [String] = []

    var isAvailable: Bool { true }

    func explain(_: InsightRequest) -> AsyncStream<InsightUpdate> {
        AsyncStream { $0.finish() }
    }

    func suggestIdentity(_ evidence: DeviceEvidence) async -> DeviceSuggestion? {
        await MainActor.run {
            asked.append(evidence.hostname ?? "")
            if asked.count == 2 {
                // Cleared first: the callback holds the rig, which holds this service.
                let callback = onSecondRequest
                onSecondRequest = nil
                callback?()
            }
        }
        return DeviceSuggestion(maker: "Lutron", model: "Caseta Smart Bridge", confidence: .high)
    }
}
