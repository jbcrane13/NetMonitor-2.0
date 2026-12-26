import Testing
import Foundation
@testable import NetMonitorCore

/// The model never states presence (#452, lead decision 2026-11-25: the app computes, the model
/// words). Sentences that say a device is online, offline, up, reachable and the like are dropped;
/// the app shows each cited device's status, last seen and the freshness line instead.
@Suite("AskPresenceFilter")
struct AskPresenceFilterTests {
    typealias Fix = AskFixture

    private static let fortyMinutesAgo = Fix.now.addingTimeInterval(-40 * 60)
    private static let staleNAS = Fix.device("Synology DS920", .storage, ip: "192.168.1.20", lastSeen: fortyMinutesAgo, latency: 2)
    private static let stale = AskSnapshot(
        devices: [staleNAS], events: [], lastScan: fortyMinutesAgo, now: Fix.now, calendar: Fix.calendar
    )
    /// A fresh scan two minutes ago that the printer missed (still online in grace), and an offline TV.
    private static let missedPrinter = Fix.device("Brother HL-L2350DW", .printer, ip: "192.168.1.57", lastSeen: Fix.now.addingTimeInterval(-600))
    private static let offlineTV = Fix.device("Living Room Apple TV", .tv, ip: "192.168.1.41", status: .offline)
    private static let fresh = AskSnapshot(
        devices: [missedPrinter, Fix.nas, offlineTV], events: [], lastScan: Fix.now.addingTimeInterval(-120),
        now: Fix.now, calendar: Fix.calendar
    )

    private func ask(_ question: String, calls: [AskToolCall], answer: String, snapshot: AskSnapshot) async -> AskAnswer {
        let model = ScriptedAskModel(scripts: [question: AskScript(calls: calls, answer: answer)])
        return await AskNetwork.answer(question, snapshot: snapshot, pinnedDeviceID: nil, model: model)
    }

    // MARK: - The lead's blocker scenarios

    @Test(arguments: [
        "Your printer is online.",
        "All devices are online.",
        "Yes.",
        "Yes, it is."
    ])
    func presenceAfterAFreshScanIsNeverTheModels(_ claim: String) async {
        let answer = await ask("Is the printer up?", calls: [.findDevices("all")], answer: claim, snapshot: Self.fresh)
        #expect(answer.text == nil, "kept: \(claim)")
        // The app says it instead: three devices looked up, two online (the printer within grace).
        #expect(answer.shownText == "2 of 3 devices are online as of the scan 2 minutes ago.")
        #expect(answer.devices.map(\.presence) == [.online, .online, .offline])
    }

    @Test(arguments: [
        "Synology DS920 has been online all day.",
        "Synology DS920 is active.",
        "Synology DS920 is available.",
        "Synology DS920 is awake.",
        "An unknown device is online.",
        "Synology DS920 is reachable on the network.",
        "Synology DS920 is back.",
        "Synology DS920 is up and responding.",
        "Synology DS920 is down."
    ])
    func presenceOnAStaleScanIsNeverTheModels(_ claim: String) async {
        let answer = await ask("Is the NAS up?", calls: [.deviceStatus("NAS")], answer: claim, snapshot: Self.stale)
        #expect(answer.text == nil, "kept: \(claim)")
        #expect(answer.shownText == AskNetwork.staleFallbackOne)
        #expect(answer.devices.map(\.presence) == [.notCheckedRecently])
        #expect(answer.freshness == Self.stale.freshnessNote)
    }

    @Test func didNotAnswerIsPresenceToo() async {
        // Real model, fresh scan (probe, 2026-11-25).
        let text = "Brother HL-L2350DW did not answer the last scan."
        let answer = await ask("Which devices are offline right now?", calls: [.findDevices("all")], answer: text, snapshot: Self.fresh)
        #expect(answer.text == nil)
    }

    @Test func aListUnderADroppedHeadingIsDroppedWithIt() async {
        // Real model, stale scan: the heading said what the list was; the list alone would still imply it.
        let text = """
        The following devices answered the last scan:
        - Synology DS920, storage, address 192.168.1.20
        """
        let answer = await ask("What's online?", calls: [.findDevices("all")], answer: text, snapshot: Self.stale)
        #expect(answer.text == nil)
        #expect(answer.shownText == AskNetwork.staleFallbackOne)
        // A list under a heading that stays is kept.
        let kept = "Saved devices:\n- Synology DS920, storage, address 192.168.1.20"
        #expect(AskPresenceFilter.filtered(kept, outputs: []) == "Saved devices: - Synology DS920, storage, address 192.168.1.20")
    }

    @Test(arguments: [
        "Synology DS920 is idle.",
        "Synology DS920 is running.",
        "Synology DS920 is working fine.",
        "Synology DS920 is live.",
        "Synology DS920 is present.",
        "Synology DS920 is missing.",
        "Synology DS920 is on.",
        "Synology DS920 is turned off.",
        "Synology DS920 is powered on.",
        "Synology DS920 was unplugged.",
        "Synology DS920 dropped off.",
        "Synology DS920 appeared in the last scan.",
        "Synology DS920 was found by the scan.",
        "Synology DS920 is visible.",
        "Synology DS920 is detected.",
        "Its status is good.",
        "Synology DS920 is sleeping.",
        "Synology DS920 is pingable.",
        "Yep.",
        "Yeah, it is.",
        "Nope.",
        "Synology DS920 is online 2 times faster.",
        "Synology DS920 is up 3 times today."
    ])
    func moreWaysToStatePresenceAreDropped(_ claim: String) async {
        let answer = await ask("Is the NAS up?", calls: [.deviceStatus("NAS")], answer: claim, snapshot: Self.stale)
        #expect(answer.text == nil, "kept: \(claim)")
    }

    @Test func onlyADropCountIsHistory() {
        for kept in ["Ring Doorbell went offline 2 times.", "Ring Doorbell went offline once.", "Ring Doorbell has gone offline twice."] {
            #expect(!AskPresenceFilter.statesPresence(kept), "dropped: \(kept)")
        }
    }

    @Test func theRestOfTheModelsTextIsShown() async {
        let text = "Synology DS920 is online. Its address is 192.168.1.20."
        let answer = await ask("Where is the NAS?", calls: [.deviceStatus("NAS")], answer: text, snapshot: Self.fresh)
        #expect(answer.text == "Its address is 192.168.1.20.")
    }

    @Test func aCountOfDropsIsHistoryNotPresence() async {
        let text = "Ring Doorbell went offline 2 times and had 2 latency spikes."
        let answer = await ask("Which devices have been flaky?", calls: [.flakyDevices("last7Days")], answer: text, snapshot: Fix.snapshot)
        #expect(answer.text == text)
    }

    // MARK: - Freshness wording

    @Test func aTimeAgoTheToolsDidNotWriteIsDropped() async {
        let text = "Synology DS920 was last seen 5 minutes ago. Its address is 192.168.1.20."
        let answer = await ask("When was the NAS seen?", calls: [.deviceStatus("NAS")], answer: text, snapshot: Self.stale)
        #expect(answer.text == "Its address is 192.168.1.20.")
    }

    @Test func aTimeAgoTheToolsWroteIsKept() async {
        let text = "Synology DS920 was last seen 40 minutes ago (2026-11-23 11:20 AM)."
        let answer = await ask("When was the NAS seen?", calls: [.deviceStatus("NAS")], answer: text, snapshot: Self.stale)
        #expect(answer.text == text)
    }

    @Test(arguments: [
        "Synology DS920 was seen just now.",
        "Synology DS920 was seen moments ago.",
        "Synology DS920 was recently checked.",
        "Synology DS920 was recently seen."
    ])
    func vagueFreshnessIsDropped(_ text: String) async {
        let answer = await ask("When was the NAS seen?", calls: [.deviceStatus("NAS")], answer: text, snapshot: Self.stale)
        #expect(answer.text == nil, "kept: \(text)")
    }

    // MARK: - What the app shows instead

    @Test func oneDeviceGetsItsOwnSummary() async {
        let missed = await ask("Is the printer up?", calls: [.findDevices("printer")], answer: "Yes.", snapshot: Self.fresh)
        #expect(missed.shownText == "Brother HL-L2350DW is online as of the scan 2 minutes ago.")
        let offline = await ask("Is the TV up?", calls: [.findDevices("Apple TV")], answer: "Yes.", snapshot: Self.fresh)
        #expect(offline.shownText == "Living Room Apple TV is offline as of the scan 2 minutes ago.")
    }

    @Test func theStaleFallbackIsSingularForOneDevice() async {
        let one = await ask("Is the NAS up?", calls: [.deviceStatus("NAS")], answer: "Yes.", snapshot: Self.stale)
        #expect(one.shownText == "This device hasn't been checked recently. Its last-seen time is below.")
        let printer = Fix.device("Brother HL-L2350DW", .printer, ip: "192.168.1.57", status: .offline, lastSeen: Self.fortyMinutesAgo)
        let two = AskSnapshot(
            devices: [Self.staleNAS, printer], events: [], lastScan: Self.fortyMinutesAgo, now: Fix.now, calendar: Fix.calendar
        )
        let both = await ask("What's online?", calls: [.findDevices("all")], answer: "Yes.", snapshot: two)
        #expect(both.shownText == "These devices haven't been checked recently. Their last-seen times are below.")
        // The saved "offline" doesn't show through an old scan.
        #expect(both.devices.map(\.presence) == [.notCheckedRecently, .notCheckedRecently])
    }

    @Test func eachCitationCarriesTheAppsStatusAndLastSeen() async {
        let answer = await ask("What's there?", calls: [.findDevices("all")], answer: "Three devices are saved.", snapshot: Self.fresh)
        #expect(answer.text == "Three devices are saved.")
        let printer = answer.devices.first { $0.id == Self.missedPrinter.id }
        // Missed the recent scan but within grace: Online, with its real last seen (lead, #583).
        #expect(printer?.presence == .online)
        #expect(printer?.lastSeen == Self.missedPrinter.lastSeen)
        #expect(answer.freshness == Self.fresh.freshnessNote)
    }

    @Test func presenceLabels() {
        // Blake's three states (#583).
        #expect(PresenceFreshness.online.label == "Online")
        #expect(PresenceFreshness.offline.label == "Offline")
        #expect(PresenceFreshness.notCheckedRecently.label == "Not checked recently")
        #expect(Fix.snapshot.presence(of: Fix.printer) == .offline)
        // No scan, or an old one: not checked recently, whatever the saved status says.
        let unscanned = AskSnapshot(devices: [Fix.nas], events: [], lastScan: nil, now: Fix.now, calendar: Fix.calendar)
        #expect(unscanned.presence(of: Fix.nas) == .notCheckedRecently)
        let old = AskSnapshot(
            devices: [Fix.printer], events: [], lastScan: Self.fortyMinutesAgo, now: Fix.now, calendar: Fix.calendar
        )
        #expect(old.presence(of: Fix.printer) == .notCheckedRecently)
        #expect(Self.stale.presence(of: Self.staleNAS) == .notCheckedRecently)
    }

    // MARK: - Events

    @Test func eventsCiteTheirDevicesWithTheFreshnessLine() async {
        // An event written without a device id still cites the device its title names.
        let unlinked = NetworkEvent(type: .deviceLeft, timestamp: Fix.date(23, 10), title: "Device Left: Synology DS920")
        let snapshot = AskSnapshot(
            devices: Fix.devices, events: Fix.events + [unlinked], lastScan: Fix.now, now: Fix.now, calendar: Fix.calendar
        )
        let answer = await ask("What left today?", calls: [.events(range: "today", type: "left")],
                               answer: "Two devices left today.", snapshot: snapshot)
        #expect(answer.devices.map(\.id) == [Fix.nas.id, Fix.printer.id])
        #expect(answer.freshness == snapshot.freshnessNote)
    }

    private static let timelineBullets = """
    - 2026-11-28 9:55 AM: Scan Complete — 5 devices found
    - 2026-11-26 6:45 AM: Device Left: Ring Doorbell
    - 2026-11-25 7:10 AM: Gateway Changed: 192.168.1.254
    - 2026-11-25 7:09 AM: Connected via Wi-Fi
    - 2026-11-25 7:02 AM: Network Disconnected
    - 2026-11-24 6:30 PM: Device Left: Ring Doorbell
    - 2026-11-23 9:00 AM: Device Joined: Brother HL-L2350DW
    """

    private static let remainingTimeline = [
        "- 2026-11-26 6:45 AM: Device Left: Ring Doorbell",
        "- 2026-11-25 7:10 AM: Gateway Changed: 192.168.1.254",
        "- 2026-11-24 6:30 PM: Device Left: Ring Doorbell",
        "- 2026-11-23 9:00 AM: Device Joined: Brother HL-L2350DW"
    ].joined(separator: " ")

    private static let scanEvent = NetworkEvent(
        type: .scanComplete, timestamp: Fix.date(28, 9, 55), title: "Scan Complete — 5 devices found"
    )

    @Test(arguments: [
        ("Seven events in the last 30 days:", "Some events in the last 30 days:"),
        ("7 events in the last 30 days:", "Some events in the last 30 days:"),
        ("1,234 events in the last 30 days:", "Some events in the last 30 days:"),
        ("There were seven events in the last 30 days:", nil),
        ("The last 7 events:", nil),
        ("Nine events in the last 30 days, newest 7:", nil),
        ("Events in the last 30 days:", "Events in the last 30 days:"),
        ("Events since 2026-11-25:", "Events since 2026-11-25:"),
        ("30 days of network events:", "30 days of network events:"),
        ("Events in the last 7 days:", "Events in the last 7 days:")
    ] as [(String, String?)])
    func aShortenedTimelineDoesNotClaimItsOriginalCount(heading: String, expectedHeading: String?) {
        let answer = "\(heading)\n\(Self.timelineBullets)"
        let expected = [expectedHeading, Self.remainingTimeline].compactMap { $0 }.joined(separator: " ")
        #expect(AskPresenceFilter.filtered(answer, outputs: []) == expected)
    }

    @Test func aSubsetHeadingRetainsItsScope() {
        let answer = "Two of your devices had spikes:\n- The NAS was online.\n- Kitchen iPad"
        #expect(AskPresenceFilter.filtered(answer, outputs: []) == "Some of your devices had spikes: - Kitchen iPad")
    }

    @Test func screeningOneListLeavesAnotherListsHeadingAlone() {
        let answer = "One printer:\n* Brother HL-L2350DW\nTwo events:\n• Connected via Wi-Fi\n• Gateway Changed"
        #expect(AskPresenceFilter.filtered(answer, outputs: []) == "One printer: * Brother HL-L2350DW Some events: • Gateway Changed")
    }

    @Test func theShortenedTimelineIsShownWithItsDatesAndCitations() async {
        let events = [
            Self.scanEvent,
            NetworkEvent(type: .deviceLeft, timestamp: Fix.date(26, 6, 45), title: "Device Left: Ring Doorbell"),
            NetworkEvent(type: .gatewayChange, timestamp: Fix.date(25, 7, 10), title: "Gateway Changed: 192.168.1.254"),
            NetworkEvent(type: .connectivityChange, timestamp: Fix.date(25, 7, 9), title: "Connected via Wi-Fi"),
            NetworkEvent(type: .connectivityChange, timestamp: Fix.date(25, 7, 2), title: "Network Disconnected"),
            NetworkEvent(type: .deviceLeft, timestamp: Fix.date(24, 18, 30), title: "Device Left: Ring Doorbell"),
            NetworkEvent(type: .deviceJoined, timestamp: Fix.date(23, 9), title: "Device Joined: Brother HL-L2350DW")
        ]
        let snapshot = AskSnapshot(devices: [], events: events, lastScan: nil, now: Fix.date(28), calendar: Fix.calendar)
        let answer = await ask("What changed on the network this week?", calls: [.events(range: "last30Days", type: "any")],
                               answer: "Seven events in the last 30 days:\n\(Self.timelineBullets)", snapshot: snapshot)
        #expect(answer.shownText == "Some events in the last 30 days: \(Self.remainingTimeline)")
        #expect(answer.events.map(\.id) == events.map(\.id))
    }

    @Test(arguments: ["One event in the last 30 days:", "Events in the last 30 days:"])
    func aListWithNoRemainingItemsUsesTheExistingFallback(heading: String) async {
        let snapshot = AskSnapshot(devices: [], events: [Self.scanEvent], lastScan: nil, now: Fix.date(28), calendar: Fix.calendar)
        let answer = await ask("What changed on the network this week?", calls: [.events(range: "last30Days", type: "any")],
                               answer: "\(heading)\n- 2026-11-28 9:55 AM: Scan Complete — 5 devices found", snapshot: snapshot)
        #expect(answer.text == nil)
        #expect(answer.shownText == AskNetwork.fallback)
        #expect(answer.events.map(\.id) == [Self.scanEvent.id])
    }

    @Test(arguments: ["", "."])
    func aDigitCountAfterEarlierTextUsesLowercaseSome(punctuation: String) async {
        let events = [
            NetworkEvent(type: .deviceLeft, timestamp: Fix.date(26, 6, 45), title: "Device Left: Ring Doorbell"),
            NetworkEvent(type: .connectivityChange, timestamp: Fix.date(25, 7, 2), title: "Network Disconnected"),
            NetworkEvent(type: .gatewayChange, timestamp: Fix.date(25, 6, 45), title: "Gateway Changed: 192.168.1.254")
        ]
        let snapshot = AskSnapshot(devices: [], events: events, lastScan: nil, now: Fix.date(28), calendar: Fix.calendar)
        let earlier = "- 2026-11-26 6:45 AM: Device Left: Ring Doorbell\(punctuation)"
        let remaining = "- 2026-11-25 6:45 AM: Gateway Changed: 192.168.1.254"
        let answer = await ask("What changed on the network this week?", calls: [.events(range: "last30Days", type: "any")],
                               answer: "\(earlier)\n2 events:\n- 2026-11-25 7:02 AM: Network Disconnected\n\(remaining)", snapshot: snapshot)
        #expect(answer.shownText == "\(earlier) some events: \(remaining)")
    }

    @Test(arguments: ["iPhone", "eero", "nas.local"])
    func droppingACountDoesNotRecaseAName(name: String) {
        let answer = "Two \(name) events:\n- Network Disconnected\n- Gateway Changed"
        #expect(AskPresenceFilter.filtered(answer, outputs: []) == "Some \(name) events: - Gateway Changed")
    }

    @Test func aMidSentenceCapitalIsAlreadyRejectedWithTheOriginalSpelledCount() throws {
        let snapshot = AskSnapshot(devices: [], events: [], lastScan: nil, now: Fix.date(28), calendar: Fix.calendar)
        var record = AskRecord()
        record.outputs = ["7 events in the last 30 days:\n\(Self.timelineBullets)"]
        let question = "What changed on the network this week?"
        let mainText = "Earlier details Seven events in the last 30 days: \(Self.remainingTimeline)"
        let lowercaseControl = "Earlier details seven events in the last 30 days: \(Self.remainingTimeline)"
        #expect(AskAnswerCheck.accepts(lowercaseControl, question: question, record: record, snapshot: snapshot))
        #expect(!AskAnswerCheck.accepts(mainText, question: question, record: record, snapshot: snapshot))

        let raw = "Earlier details\nSeven events in the last 30 days:\n\(Self.timelineBullets)"
        let filtered = try #require(AskPresenceFilter.filtered(raw, outputs: record.outputs))
        #expect(filtered == "Earlier details Some events in the last 30 days: \(Self.remainingTimeline)")
        #expect(!AskAnswerCheck.accepts(filtered, question: question, record: record, snapshot: snapshot))
    }
}
