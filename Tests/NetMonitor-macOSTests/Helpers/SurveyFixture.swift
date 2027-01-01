import CoreLocation
import Foundation
import NetMonitorCore
import Testing
@testable import NetMonitor_macOS

/// Surveys and files for the tests of replacing a survey (#680). Its files go when it does.
@MainActor
final class SurveyFixture {
    /// "UITest" survey: 25 points on a calibrated plan.
    static var inProgress: SurveyProject { HeatmapAdvisorUITestFixture.project() }

    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("replace-\(UUID().uuidString)")

    init() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    func temporaryURL(_ pathExtension: String = "netmonsurvey") -> URL {
        folder.appendingPathComponent("\(UUID().uuidString).\(pathExtension)")
    }

    /// Every file in a saved survey, by name.
    func contents(of survey: URL) throws -> [String: Data] {
        let files = try FileManager.default.contentsOfDirectory(at: survey, includingPropertiesForKeys: nil)
            .filter { !$0.hasDirectoryPath }
        return try Dictionary(uniqueKeysWithValues: files.map { try ($0.lastPathComponent, Data(contentsOf: $0)) })
    }

    /// Another survey on disk, as Finder hands it over.
    func saved(points: [Int] = [-71]) throws -> URL {
        let other = WiFiHeatmapViewModel(heatmapService: MockNoSignal(), seededSurvey: nil)
        try other.importFloorPlan(imageData: makeTestPNGData(), name: "Downstairs")
        other.measurementPoints = points.map { MeasurementPoint(floorPlanX: 0.7, floorPlanY: 0.7, rssi: $0, ssid: "TestNet") }
        let url = temporaryURL()
        try other.saveProject(to: url)
        return url
    }
}

/// No Wi-Fi signal, so a page never reads the Mac's own.
struct MockNoSignal: MacWiFiSignalProviding {
    @MainActor func currentSignal() -> SignalSnapshot? { nil }
    func scanForNearbyAPs() async -> [NearbyAP] { [] }
}

/// Holds a Wi-Fi reading until the test lets it go.
@MainActor
final class MockHeldWiFi: WiFiInfoServiceProtocol {
    var holdsReadings = true
    private var held: CheckedContinuation<Void, Never>?
    var isHolding: Bool { held != nil }
    var currentWiFi: WiFiInfo? = WiFiInfo(ssid: "TestNet", signalDBm: -50)
    let isLocationAuthorized = true
    let authorizationStatus = CLAuthorizationStatus.authorizedAlways
    func release() {
        held?.resume()
        held = nil
    }

    func requestLocationPermission() {}
    func refreshWiFiInfo() {}

    func fetchCurrentWiFi() async -> WiFiInfo? {
        if holdsReadings {
            await withCheckedContinuation { held = $0 }
        }
        return currentWiFi
    }
}
