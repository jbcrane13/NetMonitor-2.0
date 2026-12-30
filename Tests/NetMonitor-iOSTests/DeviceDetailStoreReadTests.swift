import CoreGraphics
import Foundation
import NetMonitorCore
import NetworkScanKit
import SwiftData
import SwiftUI
import Testing
import UIKit
@testable import NetMonitor_iOS

/// Changing a device while the store can't be read is an ordinary failure, not the end of the app
/// (#1020). Each test breaks the store, fails a read, then does what the user does.
@Suite("Device changes while the store can't be read (#1020)", .serialized, .timeLimit(.minutes(2)))
@MainActor
struct DeviceDetailStoreReadTests {
    private static let notSaved = "That couldn't be saved. Try again."
    private static let labelNotSaved = "The details couldn't be saved. Try again."
    nonisolated private static let labelMAC = "02:00:00:00:00:99"

    // MARK: - Label capture

    @Test func aLabelSaveIsRefused() async throws {
        let store = try FileStore()
        defer { store.close() }
        let device = LocalDevice(ipAddress: "192.0.2.50", macAddress: "")
        try store.add(device)
        let viewModel = try await labelReview(device, in: store)

        try store.breakIt()
        #expect(!viewModel.save())
        #expect(viewModel.saveError == Self.labelNotSaved)

        try store.restore()
        #expect(try store.saved(device).macAddress.isEmpty)
    }

    @Test func useThatDeviceSaysItCouldNotSave() async throws {
        let store = try FileStore()
        defer { store.close() }
        let device = LocalDevice(ipAddress: "192.0.2.51", macAddress: "")
        let owner = LocalDevice(ipAddress: "192.0.2.52", macAddress: Self.labelMAC)
        try store.add(device)
        try store.add(owner)
        let viewModel = try await labelReview(device, in: store)
        #expect(viewModel.macOutcome == .belongsTo(.saved(owner.id)))
        viewModel.values.model = "NW-AC1200" // Something the owner doesn't have, so a save would show.

        try store.breakIt()
        viewModel.saveToOwner()
        #expect(viewModel.saveError == Self.labelNotSaved)

        try store.restore()
        #expect(try store.saved(owner).identity.model == nil)
    }

    // MARK: - Suggestions

    @Test func acceptIsRefused() async throws {
        let store = try FileStore()
        defer { store.close() }
        let (viewModel, device) = try await suggested(DeviceSuggestion(maker: "Northwind", model: "NW-1", confidence: .high), in: store)
        let identity = device.identity

        try store.breakIt()
        viewModel.acceptSuggestion()
        #expect(viewModel.error == Self.notSaved)
        #expect(device.identity == identity)

        try store.restore()
        #expect(try store.saved(device).identity == identity)
    }

    @Test func dismissingASuggestedMakerIsRefused() async throws {
        let store = try FileStore()
        defer { store.close() }
        let (viewModel, device) = try await suggested(DeviceSuggestion(maker: "Northwind", model: "NW-1", confidence: .high), in: store)
        let identity = device.identity

        try store.breakIt()
        viewModel.dismissSuggestion()
        #expect(viewModel.error == Self.notSaved)
        #expect(device.identity == identity)
        #expect(viewModel.isShowingSuggestion)

        try store.restore()
        #expect(try store.saved(device).identity == identity)
    }

    /// Only a type is suggested, so no row changes. A change that was never saved is waiting.
    @Test func dismissingASuggestedTypeSavesNothing() async throws {
        let store = try FileStore()
        defer { store.close() }
        let (viewModel, device) = try await suggested(DeviceSuggestion(deviceType: .tv, confidence: .high), in: store)
        #expect(viewModel.suggestedType == .tv)

        device.notes = "never saved"
        try store.breakIt()
        viewModel.dismissSuggestion()
        #expect(!viewModel.isShowingSuggestion)
        #expect(viewModel.error == nil)

        try store.restore()
        #expect(try store.saved(device).notes == nil)
    }

    // MARK: - Notes

    /// The page's notes field and a second interface's field both go through `setNotes`.
    @Test(arguments: ["192.0.2.53", "192.0.2.54"])
    func notesAreRefusedAndTheNextKeyIsSaved(address: String) throws {
        let store = try FileStore()
        defer { store.close() }
        let row = LocalDevice(ipAddress: address, macAddress: "", notes: "Old")
        try store.add(row)
        let viewModel = offlineViewModel()
        viewModel.loadDevice(id: row.id, context: store.context)

        try store.breakIt()
        viewModel.setNotes("Older", on: row)
        #expect(viewModel.error == Self.notSaved)
        #expect(row.notes == "Old")

        try store.restore()
        #expect(try store.saved(row).notes == "Old")
        viewModel.error = nil
        viewModel.setNotes("Oldest", on: row)
        #expect(viewModel.error == nil)
        #expect(try store.saved(row).notes == "Oldest")
    }

    /// A save that fails while reads work keeps the change, to be saved later, and says nothing.
    @Test func aFailedSaveKeepsTheNotes() throws {
        let store = try FileStore()
        defer { store.close() }
        let row = LocalDevice(ipAddress: "192.0.2.55", macAddress: "")
        try store.add(row)
        let readOnly = try store.readOnlyContext()
        let id = row.id
        let loaded = try #require(try readOnly.fetch(FetchDescriptor<LocalDevice>(predicate: #Predicate { $0.id == id })).first)
        let viewModel = offlineViewModel()
        viewModel.loadDevice(id: id, context: readOnly)

        viewModel.setNotes("Typed", on: loaded)
        #expect(loaded.notes == "Typed")
        #expect(viewModel.error == nil)
        #expect(try store.saved(row).notes == nil)
        #expect(throws: (any Error).self) { try readOnly.save() }
    }

    // MARK: - Scan Ports

    @Test func aPortScanWritesNothing() async throws {
        let store = try FileStore()
        defer { store.close() }
        let discovery = MockDeviceDiscoveryService()
        discovery.discoveredDevices = [listed("192.0.2.56", name: "box-56")]
        let scanner = MockPortScannerService()
        scanner.mockResults = [PortScanResult(port: 80, state: .open)]
        let viewModel = offlineViewModel(discovery: discovery, scanner: scanner)
        viewModel.loadDevice(ipAddress: "192.0.2.56", context: store.context)
        let device = try #require(viewModel.device)
        try store.context.save()

        try store.breakIt()
        await viewModel.scanPorts()
        #expect(scanner.scannedHosts == ["192.0.2.56"])
        #expect(device.openPorts == nil)

        try store.restore()
        #expect(try store.saved(device).openPorts == nil)
    }

    // MARK: - The page

    /// Typing in each notes field, on the real page: saved at once, and refused with an alert once
    /// the store can't be read. The device's maker, model and type are known and no scan lists it,
    /// so the page probes nothing and asks no model.
    @Test(arguments: [false, true])
    func typingInANotesFieldOnThePage(secondInterface: Bool) async throws {
        let store = try FileStore()
        defer { store.close() }
        let primary = LocalDevice(ipAddress: "192.0.2.57", macAddress: "02:00:00:00:00:57", notes: "Main")
        let member = LocalDevice(ipAddress: "192.0.2.58", macAddress: "02:00:00:00:00:58", notes: "Member")
        let group = UUID()
        for row in [primary, member] {
            row.deviceGroupID = group
            row.groupPrimaryID = primary.id
            row.manufacturer = "Northwind"
            row.modelName = "NW-1"
            row.deviceType = .storage
            try store.add(row)
        }
        // Only the field's binding may save what is typed.
        store.context.autosaveEnabled = false
        let typedInto = secondInterface ? member : primary
        let before = secondInterface ? "Member" : "Main"

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let previousWindow = scene.keyWindow
        let hosting = UIHostingController(rootView: NavigationStack {
            DeviceDetailView(deviceID: primary.id)
        }.environment(\.modelContext, store.context))
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previousWindow?.makeKey()
        }

        var field: UITextView?
        await waitUntil({
            window.layoutIfNeeded()
            field = textViews(in: window).first { $0.text == before }
            return field != nil
        }, timeout: stallTolerance)
        let text = try #require(field)
        text.becomeFirstResponder()
        text.selectedRange = NSRange(location: text.text.utf16.count, length: 0)
        text.insertText("!")
        // Read at once, with no await: no other task can have saved it in between.
        #expect(try store.saved(typedInto).notes == before + "!")
        #expect(hosting.presentedViewController == nil)

        try store.breakIt()
        text.insertText("?")
        await waitUntil({ hosting.presentedViewController is UIAlertController }, timeout: stallTolerance)
        let alert = try #require(hosting.presentedViewController as? UIAlertController)
        #expect(alert.title == "Couldn't Save")
        #expect(alert.message == Self.notSaved)
        // On screen, for the picture.
        await waitUntil({ alert.view.window != nil && !alert.isBeingPresented }, timeout: stallTolerance)
        #expect(alert.view.window != nil)
        let picture = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        try Attachment.record(Array(#require(picture.pngData())), named: "1020-refused-\(secondInterface ? "interface" : "notes").png")

        try store.restore()
        #expect(try store.saved(typedInto).notes == before + "!")
    }

    private func textViews(in view: UIView) -> [UITextView] {
        ((view as? UITextView).map { [$0] } ?? []) + view.subviews.flatMap { textViews(in: $0) }
    }

    // MARK: - Fixtures

    /// Nothing real behind it, and nothing listed unless a test lists it.
    private func offlineViewModel(
        discovery: MockDeviceDiscoveryService = MockDeviceDiscoveryService(),
        scanner: MockPortScannerService = MockPortScannerService()
    ) -> DeviceDetailViewModel {
        DeviceDetailViewModel(
            macLookupService: MockMACVendorLookupService(vendor: nil), nameResolver: MockDeviceNameResolver(hostname: nil),
            portScanner: scanner, bonjourService: MockBonjourDiscoveryService(),
            deviceDiscoveryService: discovery,
            suggester: DeviceSuggester(service: MockInsightService(isAvailable: false), store: DeviceSuggestionStore()),
            joinClock: .forTests
        )
    }

    private func listed(_ ip: String, name: String) -> DiscoveredDevice {
        DiscoveredDevice(
            ipAddress: ip, hostname: name, vendor: nil, macAddress: nil, latency: nil, discoveredAt: Date(), source: .local
        )
    }

    /// The page of a listed device the model has made `suggestion` about.
    private func suggested(
        _ suggestion: DeviceSuggestion, in store: FileStore
    ) async throws -> (DeviceDetailViewModel, LocalDevice) {
        let discovery = MockDeviceDiscoveryService()
        discovery.discoveredDevices = [listed("192.0.2.53", name: "livingroom-tv")]
        let defaults = try #require(UserDefaults(suiteName: "DeviceDetailStoreRead.\(UUID().uuidString)"))
        let viewModel = DeviceDetailViewModel(
            macLookupService: MockMACVendorLookupService(vendor: nil), nameResolver: MockDeviceNameResolver(hostname: nil),
            portScanner: MockPortScannerService(), bonjourService: MockBonjourDiscoveryService(), deviceDiscoveryService: discovery,
            suggester: DeviceSuggester(
                service: MockInsightService(suggestion: suggestion), store: DeviceSuggestionStore(defaults: defaults)
            ),
            joinClock: .forTests
        )
        viewModel.loadDevice(ipAddress: "192.0.2.53", context: store.context)
        await viewModel.suggestionTask?.value
        #expect(viewModel.isShowingSuggestion)
        return try (viewModel, #require(viewModel.device))
    }

    private struct LabelLines: LabelTextRecognizerProtocol {
        func prewarm() async {}
        func recognizeText(in _: CGImage) async -> [String] {
            ["Northwind Networks", "Model: NW-AC1200", "MAC: \(DeviceDetailStoreReadTests.labelMAC)"]
        }
    }

    /// The label sheet at its review step, with an empty live scan.
    private func labelReview(_ device: LocalDevice, in store: FileStore) async throws -> LabelCaptureViewModel {
        let clock = NetworkJoinClock(changes: AsyncStream<String>.makeStream().stream)
        let viewModel = LabelCaptureViewModel(
            reader: LabelReader(
                recognizer: LabelLines(), extractor: FixedLabelFieldExtractor(answer: nil), insight: UnavailableInsightService()
            ),
            isScanning: { false }, liveScan: { [] }, liveScanToken: { clock.token(for: nil) }, joinClock: clock, testImage: { nil }
        )
        viewModel.configure(device: device, context: store.context)
        let image = CGContext(
            data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )?.makeImage()
        try await viewModel.read(#require(image))
        return viewModel
    }
}

private let storeFolder = FileManager.default.temporaryDirectory.appending(path: "NetMonitorTests-DeviceDetail", directoryHint: .isDirectory)

/// A store in a file, which the test can make unreadable and put back. The files are left for the
/// simulator to clear: SwiftData keeps a store open for as long as the process runs.
@MainActor
private final class FileStore {
    let container: ModelContainer
    var context: ModelContext { container.mainContext }
    private let url: URL
    private var files: UnreadableStore
    private var readOnly: ModelContainer?

    private static let schema = Schema([
        LocalDevice.self, MonitoringTarget.self, ToolResult.self, SpeedTestResult.self, PairedMac.self
    ])

    init() throws {
        try FileManager.default.createDirectory(at: storeFolder, withIntermediateDirectories: true)
        url = storeFolder.appending(path: "DeviceDetail-\(UUID().uuidString).store")
        let configuration = ModelConfiguration(schema: Self.schema, url: url, cloudKitDatabase: .none)
        container = try ModelContainer(for: Self.schema, configurations: configuration)
        HostedPageStores.keep(container)
        files = UnreadableStore(at: url)
    }

    func add(_ device: LocalDevice) throws {
        context.insert(device)
        try context.save()
    }

    /// The same store, opened so that every save fails.
    func readOnlyContext() throws -> ModelContext {
        let configuration = ModelConfiguration(schema: Self.schema, url: url, allowsSave: false, cloudKitDatabase: .none)
        let container = try ModelContainer(for: Self.schema, configurations: configuration)
        HostedPageStores.keep(container)
        readOnly = container
        return container.mainContext
    }

    /// Makes the store unreadable and fails one read, as the app has by the time the user acts.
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
