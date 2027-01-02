import Foundation
import Testing
@testable import NetMonitorCore

/// #693: a request's context (the report's date, an alert's time, a digest's period) is not data.
/// It grounds a number only where the answer repeats it whole, so the day of the month never
/// grounds a count of devices.
@Suite("InsightGrounding context values")
struct InsightGroundingContextTests {
    static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .gmt
        return calendar
    }()

    /// A time on 3 December 2026, UTC.
    static func december3(hour: Int, minute: Int) -> Date {
        utc.date(from: DateComponents(year: 2026, month: 12, day: 3, hour: hour, minute: minute)) ?? .distantPast
    }

    // MARK: - Report date

    /// A router online and a printer offline, scanned a minute before a report made on the 3rd.
    func report() throws -> InsightRequest {
        let now = Self.december3(hour: 0, minute: 5)
        let router = LocalDevice(ipAddress: "192.168.1.1", macAddress: "", customName: "Router", status: .online)
        let printer = LocalDevice(ipAddress: "192.168.1.40", macAddress: "", customName: "Printer", status: .offline)
        for device in [router, printer] {
            device.lastSeen = now.addingTimeInterval(-60)
        }
        printer.lastSeen = now.addingTimeInterval(-3600)
        return try #require(ReportSummaryBuilder.request(
            devices: [router, printer], toolResults: [], speedTests: [],
            presence: PresenceSnapshot(lastScans: [nil: now - 60], now: now), now: now, calendar: Self.utc
        ))
    }

    @Test func theReportDatesDayDoesNotGroundACount() throws {
        let request = try report()
        #expect(request.facts.first == "Report date: December 3, 2026")
        #expect(!InsightGrounding.isGrounded("Three devices are offline.", in: request))
        #expect(!InsightGrounding.isGrounded("3 devices are offline.", in: request))
        #expect(!InsightGrounding.isGrounded("2026 devices are offline.", in: request))
    }

    @Test func theReportDateRepeatedWholeIsGrounded() throws {
        let request = try report()
        #expect(InsightGrounding.isGrounded("One of the 2 devices is offline.", in: request))
        #expect(InsightGrounding.isGrounded("As of December 3, 2026, one of the 2 devices is offline.", in: request))
        // The date gives no cover to another number beside it.
        #expect(!InsightGrounding.isGrounded("As of December 3, 2026, three devices are offline.", in: request))
    }

    // MARK: - Alert time

    func alert(hour: Int, minute: Int) -> InsightRequest {
        let device = NotificationDevice(name: "Pixel-8", ipAddress: "192.168.1.57", maker: "Google", deviceType: .phone)
        return NotificationSummaryBuilder.request(for: .newDevice(device), now: Self.december3(hour: hour, minute: minute), calendar: Self.utc)
    }

    @Test func anAlertsTimeDoesNotGroundADuration() {
        let request = alert(hour: 15, minute: 3)
        #expect(request.facts.last == "Time: 3:03 PM")
        #expect(!InsightGrounding.isGrounded("Pixel-8 joined 3 minutes ago.", in: request))
        #expect(!InsightGrounding.isGrounded("Pixel-8 joined three minutes ago.", in: request))
    }

    @Test func anAlertsTimeRepeatedWholeIsGrounded() {
        #expect(InsightGrounding.isGrounded(
            "A Google phone, Pixel-8 (192.168.1.57), joined the network at 3:03 PM.", in: alert(hour: 15, minute: 3)
        ))
        let evening = alert(hour: 20, minute: 14)
        #expect(InsightGrounding.isGrounded("A Google phone, Pixel-8 (192.168.1.57), joined the network at 8:14 PM.", in: evening))
        #expect(!InsightGrounding.isGrounded("Pixel-8 joined 3 minutes ago.", in: evening))
        // Another time is not this alert's time.
        #expect(!InsightGrounding.isGrounded("Pixel-8 joined the network at 8:14 AM and again at 14:08.", in: evening))
    }

    // MARK: - Digest subjects

    /// Two devices joined in the day before noon on 3 December.
    func digest(subject: String? = nil) throws -> InsightRequest {
        let now = Self.december3(hour: 12, minute: 0)
        let events = [("speaker.local", "192.168.1.51"), ("Camera", "192.168.1.50")].map { name, address in
            NetworkEvent(type: .deviceJoined, timestamp: now.addingTimeInterval(-1800), title: "Device Joined: \(name)", details: address)
        }
        let from = now.addingTimeInterval(-86400)
        let request = subject.map { ChangeDigestBuilder.request(events: events, from: from, to: now, subject: $0) }
            ?? ChangeDigestBuilder.request(events: events, from: from, to: now)
        return try #require(request)
    }

    @Test func theDashboardDigestsPeriodDoesNotGroundACount() throws {
        let request = try digest()
        #expect(request.subject == "Network changes in the last 24 hours")
        #expect(!InsightGrounding.isGrounded("24 devices joined the network.", in: request))
        #expect(InsightGrounding.isGrounded("2 devices joined the network.", in: request))
        #expect(InsightGrounding.isGrounded("Two devices joined the network in the last 24 hours.", in: request))
    }

    @Test func theTimelineDigestsDayDoesNotGroundACount() throws {
        let request = try digest(subject: ChangeDigestBuilder.daySubject(Self.december3(hour: 12, minute: 0), filter: nil, calendar: Self.utc))
        #expect(request.subject == "Network events on December 3, 2026")
        #expect(!InsightGrounding.isGrounded("Three devices joined the network.", in: request))
        #expect(InsightGrounding.isGrounded("On December 3, 2026, 2 devices joined the network.", in: request))
    }

    // MARK: - The past-devices label

    @Test func thePastDevicesWindowDoesNotGroundACount() {
        let days = PresenceFreshness.pastDeviceDays
        let request = InsightRequest(
            subject: "Network report",
            facts: ["Report date: December 20, 2026", "Number of devices: 2", "Past devices (not seen for \(days) days): 1"],
            observations: [], kind: .summary
        )
        #expect(!InsightGrounding.isGrounded("\(days) devices are past devices.", in: request))
        #expect(InsightGrounding.isGrounded("1 past device was not seen for \(days) days.", in: request))
        // The model writes it this way too; the phrase still gives no cover to a count beside it.
        #expect(InsightGrounding.isGrounded("1 device has not been seen for \(days) days.", in: request))
        #expect(!InsightGrounding.isGrounded("\(days) devices have not been seen for \(days) days.", in: request))
        // Outside that phrase the days ground nothing.
        #expect(!InsightGrounding.isGrounded("1 device was offline for \(days) days.", in: request))
    }

    // MARK: - Other requests are unchanged

    /// Ask Network grounds an answer in the question, which is a summary's subject.
    @Test func aQuestionsNumbersStillGroundItsAnswer() {
        let request = InsightRequest(
            subject: "Were there 3 events on the 192.168.1.40 printer?", facts: ["Printer: offline"], kind: .summary
        )
        #expect(InsightGrounding.isGrounded("The printer at 192.168.1.40 is offline; 3 events were not found.", in: request))
    }

    @Test func aTimeInAToolResultStillGroundsItsNumber() {
        let request = InsightRequest(subject: "Ping 192.168.1.1", facts: ["Time: 12 ms", "Report date: 3 replies"], observations: [])
        #expect(InsightGrounding.isGrounded("The reply took 12 ms, with 3 replies.", in: request))
    }
}
