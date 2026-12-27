import Testing
import NetMonitorCore
import SwiftData
import SwiftUI
import UIKit
import Vision
import os
@testable import NetMonitor_iOS

@Suite("Settings export read failures", .serialized)
@MainActor
struct SettingsExportFailureTests {
    @Test(arguments: PDFExportFault.cases)
    func theSettingsPDFButtonShowsTheErrorAndCanExportAfterRecovery(fault: PDFExportFault) async throws {
        let observations = ExportTestReads()
        let store = try observations.makeStore()
        let report = FileManager.default.temporaryDirectory.appendingPathComponent("netmonitor-report.pdf")
        let previousReport = try? Data(contentsOf: report)
        if FileManager.default.fileExists(atPath: report.path) {
            try #require(previousReport != nil, "Leave an unexpected destination untouched")
        }
        var ownsBlockedDestination = false
        defer {
            if ownsBlockedDestination {
                try? FileManager.default.removeItem(at: report)
            }
            if let previousReport {
                try? previousReport.write(to: report)
            } else {
                try? FileManager.default.removeItem(at: report)
            }
        }

        try await withHostedSettings(store: store) { hosting in
            let button = try await findExportButton(in: hosting.view)
            switch fault {
            case let .read(dataset):
                observations.fail(dataset)
            case .write:
                if previousReport != nil { try FileManager.default.removeItem(at: report) }
                try FileManager.default.createDirectory(at: report, withIntermediateDirectories: false)
                ownsBlockedDestination = true
            }
            button()
            try await waitForExport { hosting.descendant(of: UIAlertController.self) != nil ||
                hosting.descendant(of: UIActivityViewController.self) != nil
            }

            switch fault {
            case let .read(dataset):
                #expect(observations.count(for: dataset) == 1)
                #expect((try? Data(contentsOf: report)) == previousReport)
            case .write:
                var isDirectory: ObjCBool = false
                #expect(FileManager.default.fileExists(atPath: report.path, isDirectory: &isDirectory) && isDirectory.boolValue)
                try FileManager.default.removeItem(at: report)
                ownsBlockedDestination = false
            }
            #expect(hosting.descendant(of: UIActivityViewController.self) == nil)
            let alert = try #require(hosting.descendant(of: UIAlertController.self))
            #expect(alert.title == "Couldn't create export file")

            observations.fail(nil)
            await alert.dismiss(animated: false)
            let retry = try await findExportButton(in: hosting.view)
            retry()
            try await waitForExport { hosting.descendant(of: UIActivityViewController.self) != nil }
            #expect(try (Data(contentsOf: report)).starts(with: Data("%PDF".utf8)))
            await hosting.dismiss(animated: false)
        }
    }

    @Test(arguments: ExportOption.allCases, [DataExportService.ExportFormat.json, .csv])
    func anUnreadableStoreDoesNotProduceAnExport(option: ExportOption, format: DataExportService.ExportFormat) throws {
        let schema = Schema([LocalDevice.self, ToolResult.self, SpeedTestResult.self])
        let context = try DeviceReadFixture.corruptedContext(schema: schema)
        #expect(throws: (any Error).self) {
            try SettingsView.exportData(option: option, format: format, in: context)
        }
    }

    @Test(arguments: ExportOption.allCases, [DataExportService.ExportFormat.json, .csv])
    func aReadableEmptyStoreKeepsItsExportFormat(option: ExportOption, format: DataExportService.ExportFormat) throws {
        let schema = Schema([LocalDevice.self, ToolResult.self, SpeedTestResult.self])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let store = try ModelContainer(for: schema, configurations: [configuration])
        let (data, _) = try SettingsView.exportData(option: option, format: format, in: store.mainContext)
        let exported = try #require(data)
        if format == .json {
            let rows = try JSONSerialization.jsonObject(with: exported) as? [[String: Any]]
            #expect(rows?.isEmpty == true)
        } else {
            let csv = try #require(String(data: exported, encoding: .utf8))
            let lines = csv.split(whereSeparator: \.isNewline)
            #expect(lines.count == 1)
            #expect(lines.first?.hasPrefix("id,") == true)
        }
    }

    @Test(arguments: ExportOption.allCases, [DataExportService.ExportFormat.json, .csv])
    func theSettingsMenuReportsUnreadableData(option: ExportOption, format: DataExportService.ExportFormat) async throws {
        let observations = ExportTestReads()
        let store = try observations.makeStore()
        try await withHostedSettings(store: store) { hosting in
            let action = try await findMenuAction(option: option, format: format, in: hosting.view)
            let dataset = ExportDataset(option: option)
            observations.fail(dataset)
            try await assertExportError(on: hosting, option: option, format: format) {
                action()
                #expect(observations.count(for: dataset) == 1)
            }
        }
    }

    private func assertExportError(
        on hosting: UIViewController, option: ExportOption, format: DataExportService.ExportFormat,
        invoking action: () -> Void
    ) async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(ExportDataset(option: option).fileName)
            .appendingPathExtension(format.fileExtension)
        let previous = try? Data(contentsOf: url)
        let originalModification = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        if FileManager.default.fileExists(atPath: url.path) {
            try #require(previous != nil, "Leave an unexpected existing export alone")
        }
        let staleExport = Data("Output from an earlier export".utf8)
        try staleExport.write(to: url)
        defer {
            if let previous {
                try? previous.write(to: url)
                if let originalModification {
                    try? FileManager.default.setAttributes([.modificationDate: originalModification], ofItemAtPath: url.path)
                }
            } else {
                try? FileManager.default.removeItem(at: url)
            }
        }
        let modification = try #require(url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)

        action()
        try await waitForExport("The failed menu action must present its error") {
            hosting.presentedViewController != nil || hosting.descendant(of: UIAlertController.self) != nil
        }
        #expect(hosting.descendant(of: UIActivityViewController.self) == nil)
        #expect(try Data(contentsOf: url) == staleExport)
        #expect(try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == modification)
        let alert = try #require(hosting.descendant(of: UIAlertController.self))
        #expect(alert.title == "Couldn't create export file")
        await alert.dismiss(animated: false)
        try await waitForExport { hosting.presentedViewController == nil }
    }

    private func findMenuAction(
        option: ExportOption, format: DataExportService.ExportFormat, in view: UIView
    ) async throws -> () -> Void {
        let title = "Export as \(format.rawValue)"
        let control = try await findInSettingsList(view) { cell in
            guard cell.accessibilityIdentifier == "settings_button_export\(option.rawValue)" ||
                (try? cell.exportLabelMatches(option.label, exact: true)) == true else { return nil as UIButton? }
            return cell.exportSubviews(of: UIButton.self).first { $0.menu != nil }
        }
        // SwiftUI populates the real UIKit menu just before presentation. Run that step,
        // then dispatch the menu's own action through UIKit.
        control.sendActions(for: .menuActionTriggered)
        let action = try #require(control.menu?.exportAction(titled: title), "The Settings menu must offer the requested format")
        return { control.sendAction(action) }
    }

    private func withHostedSettings(store: ModelContainer, check: (UIViewController) async throws -> Void) async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let hosting = UIHostingController(rootView: NavigationStack {
            SettingsView()
                .modelContainer(store)
                .buttonStyle(ExportActionStyle())
        })
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            previousWindow?.makeKey()
        }

        try await check(hosting)
    }

    private func findExportButton(in view: UIView) async throws -> () -> Void {
        try await findInSettingsList(view) { cell in
            guard cell.accessibilityIdentifier == "export_button_pdf" ||
                (try? cell.exportLabelMatches("Export Full Report")) == true else { return nil }
            return cell.firstSubview(of: ExportControlMarker.self)?.trigger
        }
    }

    private func findInSettingsList<T>(_ view: UIView, matching: (UICollectionViewCell) -> T?) async throws -> T {
        var list: UICollectionView?
        try await waitForExport {
            list = view.firstSubview(of: UICollectionView.self)
            return list.map { $0.bounds.height > 0 && $0.contentSize.height > $0.bounds.height } ?? false
        }
        let collection = try #require(list)
        let inset = collection.adjustedContentInset
        let maximumOffset = collection.contentSize.height - collection.bounds.height + inset.bottom
        var offset = -inset.top
        repeat {
            collection.setContentOffset(CGPoint(x: 0, y: offset), animated: false)
            collection.layoutIfNeeded()
            // Let the SwiftUI list mount the controls for this part of the Settings page.
            try await Task.sleep(for: .milliseconds(80))
            for cell in collection.visibleCells where collection.bounds.contains(cell.frame) {
                if let result = matching(cell) { return result }
            }
            offset += collection.bounds.height / 2
        } while offset <= maximumOffset + collection.bounds.height / 2
        throw SettingsExportTestFailure.controlNotFound
    }

    private func waitForExport(_ message: String = "The awaited Settings export UI state must appear", _ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(40))
        } while ContinuousClock.now < deadline
        try #require(ready(), Comment(rawValue: message))
    }
}

private extension UIView {
    func firstSubview<T: UIView>(of _: T.Type) -> T? {
        if let found = self as? T { return found }
        return subviews.lazy.compactMap { $0.firstSubview(of: T.self) }.first
    }

    // SwiftUI does not populate the hosted list's UIKit accessibility identifiers on every runtime.
    // Use the rendered label only to locate the button, never to assert the export outcome.
    func exportSubviews<T: UIView>(of _: T.Type) -> [T] {
        (self as? T).map { [$0] } ?? subviews.flatMap { $0.exportSubviews(of: T.self) }
    }

    func exportLabelMatches(_ label: String, exact: Bool = false) throws -> Bool {
        guard !bounds.isEmpty else { return false }
        let image = UIGraphicsImageRenderer(bounds: bounds).image { _ in
            drawHierarchy(in: bounds, afterScreenUpdates: true)
        }
        guard let cgImage = image.cgImage else { return false }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        try VNImageRequestHandler(cgImage: cgImage).perform([request])
        return (request.results ?? []).contains {
            guard let text = $0.topCandidates(1).first?.string else { return false }
            if exact { return text.caseInsensitiveCompare(label) == .orderedSame }
            return text.localizedCaseInsensitiveContains(label)
        }
    }

}

private enum SettingsExportTestFailure: Error { case controlNotFound }

private extension UIMenu {
    func exportAction(titled title: String) -> UIAction? {
        for element in children {
            if let action = element as? UIAction, action.title == title { return action }
            if let found = (element as? UIMenu)?.exportAction(titled: title) { return found }
        }
        return nil
    }
}

private struct ExportActionStyle: PrimitiveButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .onTapGesture(perform: configuration.trigger)
            .background(ExportControlProbe(trigger: configuration.trigger))
    }
}

private final class ExportControlMarker: UIView {
    var trigger: (() -> Void)?
}

private struct ExportControlProbe: UIViewRepresentable {
    let trigger: () -> Void

    func makeUIView(context _: Context) -> ExportControlMarker {
        let marker = ExportControlMarker()
        marker.isUserInteractionEnabled = false
        return marker
    }

    func updateUIView(_ marker: ExportControlMarker, context _: Context) {
        marker.trigger = trigger
    }
}

private extension UIViewController {
    func descendant<T: UIViewController>(of _: T.Type) -> T? {
        if let found = self as? T { return found }
        if let found = presentedViewController?.descendant(of: T.self) { return found }
        return children.lazy.compactMap { $0.descendant(of: T.self) }.first
    }
}

enum PDFExportFault: Sendable {
    case read(ExportDataset)
    case write

    static let cases = ExportDataset.allCases.map(Self.read) + [.write]
}

enum ExportDataset: CaseIterable, Sendable {
    case devices
    case tools
    case speedTests

    init(option: ExportOption) {
        switch option {
        case .devices: self = .devices
        case .toolResults: self = .tools
        case .speedTests: self = .speedTests
        }
    }

    var fileName: String {
        switch self {
        case .devices: "netmonitor-devices"
        case .tools: "netmonitor-tool-results"
        case .speedTests: "netmonitor-speed-tests"
        }
    }

    init?(model: any PersistentModel.Type) {
        switch model {
        case is LocalDevice.Type: self = .devices
        case is ToolResult.Type: self = .tools
        case is SpeedTestResult.Type: self = .speedTests
        default: return nil
        }
    }
}

private final class ExportTestReads: Sendable {
    private struct State: Sendable {
        var fault: ExportDataset?
        var counts: [ExportDataset: Int] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func fail(_ dataset: ExportDataset?) {
        state.withLock { $0.fault = dataset }
    }

    func count(for dataset: ExportDataset) -> Int {
        state.withLock { $0.counts[dataset, default: 0] }
    }

    func fetch(_ model: any PersistentModel.Type) throws {
        guard let dataset = ExportDataset(model: model) else { return }
        let fails = state.withLock { state in
            state.counts[dataset, default: 0] += 1
            return state.fault == dataset
        }
        if fails { throw CocoaError(.fileReadCorruptFile) }
    }

    @MainActor
    func makeStore() throws -> ModelContainer {
        let schema = Schema([LocalDevice.self, ToolResult.self, SpeedTestResult.self, MonitoringTarget.self])
        let store = try ModelContainer(for: schema, configurations: [ExportTestConfiguration(schema: schema, reads: self)])
        HostedPageStores.keep(store)
        return store
    }
}

private struct ExportTestConfiguration: DataStoreConfiguration {
    typealias Store = ExportTestStore

    let name = UUID().uuidString
    var schema: Schema?
    let reads: ExportTestReads

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.name == rhs.name }
    func hash(into hasher: inout Hasher) { hasher.combine(name) }

    func validate() throws {
        guard schema != nil else { throw CocoaError(.fileReadUnknown) }
    }
}

private final class ExportTestStore: DataStore {
    let configuration: ExportTestConfiguration
    let schema: Schema
    var identifier: String { configuration.name }

    init(_ configuration: ExportTestConfiguration, migrationPlan _: (any SchemaMigrationPlan.Type)?) throws {
        guard let schema = configuration.schema else { throw CocoaError(.fileReadUnknown) }
        self.configuration = configuration
        self.schema = schema
    }

    func fetch<T>(_ request: DataStoreFetchRequest<T>) throws -> DataStoreFetchResult<T, DefaultSnapshot> {
        try configuration.reads.fetch(T.self)
        return DataStoreFetchResult(descriptor: request.descriptor, fetchedSnapshots: [])
    }

    func fetchCount(_ request: DataStoreFetchRequest<some PersistentModel>) throws -> Int {
        try fetch(request).fetchedSnapshots.count
    }

    func fetchIdentifiers(_ request: DataStoreFetchRequest<some PersistentModel>) throws -> [PersistentIdentifier] {
        try fetch(request).fetchedSnapshots.map(\.persistentIdentifier)
    }

    func save(_: DataStoreSaveChangesRequest<DefaultSnapshot>) throws -> DataStoreSaveChangesResult<DefaultSnapshot> {
        throw CocoaError(.fileWriteNoPermission)
    }

    func erase() throws { throw CocoaError(.fileWriteNoPermission) }
    func initializeState(for _: EditingState) {}
    func invalidateState(for _: EditingState) {}

    func cachedSnapshots(
        for _: [PersistentIdentifier], editingState _: EditingState
    ) throws -> [PersistentIdentifier: DefaultSnapshot] { [:] }
}
