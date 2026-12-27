import NetMonitorCore
import SwiftData
import SwiftUI
import Testing
import UIKit
@testable import NetMonitor_iOS

/// What the heatmap page says about a survey it can't open (#951).
@Suite("Heatmap survey that can't be opened (#951)", .serialized)
@MainActor
struct HeatmapOpenFailureTests {
    @Test func aDamagedSurveySaysWhatIsWrongWithIt() async throws {
        let survey = throwawayHeatmapFolder().appendingPathComponent("Flat.netmonsurvey")
        defer { try? FileManager.default.removeItem(at: survey.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: survey, withIntermediateDirectories: true)
        // The first-run Wi-Fi shortcut sheet would come up over the alert.
        let seen = UserDefaults.standard.object(forKey: AppSettings.Keys.hasSeenShortcutSetup)
        UserDefaults.standard.setBool(true, forAppKey: AppSettings.Keys.hasSeenShortcutSetup)
        defer { UserDefaults.standard.set(seen, forKey: AppSettings.Keys.hasSeenShortcutSetup) }
        // As a file opened from Files arrives.
        let router = DeepLinkRouter()
        router.handle(url: survey)

        let container = try ModelContainer(for: LocalDevice.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(
            rootView: NavigationStack { HeatmapSurveyView() }.environment(router).modelContainer(container)
        )
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousWindow?.makeKey()
        }

        await waitUntil({ window.alert != nil }, timeout: .seconds(15))
        let alert = try #require(window.alert)
        #expect(alert.title == "Error")
        #expect(alert.message == "survey.json is missing from the survey bundle")
    }
}

private extension UIWindow {
    /// The alert on top of the window's page.
    var alert: UIAlertController? {
        var top = rootViewController
        while let next = top?.presentedViewController {
            top = next
        }
        return top as? UIAlertController
    }
}
