import Foundation
import Testing
@preconcurrency import UserNotifications
@testable import NetMonitorCore

@MainActor
private final class FakeNotificationPoster: NotificationRequestPosting {
    private(set) var requests: [UNNotificationRequest] = []
    func post(_ request: UNNotificationRequest) { requests.append(request) }
}

/// Alerts post through the injected poster and honor each toggle (#403).
@Suite("NotificationService posting")
@MainActor
struct NotificationPostingTests {
    private func makeService() -> (NotificationService, FakeNotificationPoster, UserDefaults, String) {
        let suite = "NotificationPostingTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        let poster = FakeNotificationPoster()
        return (NotificationService(poster: poster, defaults: defaults), poster, defaults, suite)
    }

    @Test func freshInstallPostsTargetDownAndNewDeviceAlerts() {
        let (service, poster, defaults, suite) = makeService()
        defer { defaults.removePersistentDomain(forName: suite) }

        service.notifyTargetDown(name: "Router", host: "192.168.1.1")
        service.notifyNewDevice(ipAddress: "192.168.1.50", hostname: "phone")

        #expect(poster.requests.map(\.content.categoryIdentifier) == [
            NotificationService.targetDownCategory,
            NotificationService.newDeviceCategory
        ])
    }

    @Test func targetDownToggleOffStopsOnlyThatAlert() {
        let (service, poster, defaults, suite) = makeService()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: NotificationService.targetDownAlertKey)

        service.notifyTargetDown(name: "Router", host: "192.168.1.1")
        service.notifyNewDevice(ipAddress: "192.168.1.50", hostname: nil)

        #expect(poster.requests.map(\.content.categoryIdentifier) == [NotificationService.newDeviceCategory])
    }

    @Test func newDeviceToggleOffStopsOnlyThatAlert() {
        let (service, poster, defaults, suite) = makeService()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: NotificationService.newDeviceAlertKey)

        service.notifyTargetDown(name: "Router", host: "192.168.1.1")
        service.notifyNewDevice(ipAddress: "192.168.1.50", hostname: nil)

        #expect(poster.requests.map(\.content.categoryIdentifier) == [NotificationService.targetDownCategory])
    }

    /// #1074: two targets at one address keep separate notices, a repeat for one target replaces its
    /// own, and an alert without a target keeps the address's identifier.
    @Test func aNoticeReplacesOnlyItsOwnTargetsNotice() {
        let (service, poster, defaults, suite) = makeService()
        defer { defaults.removePersistentDomain(forName: suite) }
        let (host, nas, phone) = ("192.0.2.1", UUID(), UUID())
        let posts: [(UUID?) -> Void] = [
            { service.notifyTargetDown(name: "NAS", host: host, targetID: $0) },
            { service.notifyTargetRecovered(name: "NAS", host: host, targetID: $0) },
            { service.notifyTargetLatency(name: "NAS", host: host, targetID: $0, latency: 612, thresholdMs: 500) }
        ]
        for (post, prefix) in zip(posts, ["target-down", "target-recovered", "high-latency"]) {
            let start = poster.requests.count
            [nas, phone, nas, nil].forEach(post)
            let ids = poster.requests[start...].map(\.identifier)
            #expect(ids[0] != ids[1])
            #expect(ids[0] == ids[2])
            #expect(ids[3] == "\(prefix)-\(host)")
        }
    }
}
