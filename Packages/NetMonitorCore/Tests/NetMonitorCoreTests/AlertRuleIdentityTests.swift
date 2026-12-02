import Foundation
import Testing
@testable import NetMonitorCore

@Suite("Alert rules: stable device identity and duration (#450)")
struct AlertRuleIdentityTests {
    private let nasID = UUID()

    private func nas(named name: String, id: UUID? = nil) -> AlertRuleSubject {
        AlertRuleSubject(name: name, ipAddress: "10.0.0.50", macAddress: "AA:BB:CC:00:00:50", deviceType: .storage, deviceID: id ?? nasID)
    }

    /// Rules saved before #450, exactly as the shipped encoder wrote them.
    @Test func rulesSavedBeforeTheIdentityFieldStillDecode() throws {
        let saved = """
        [{"conditions":{"device":"Office Printer","deviceType":"printer"},"id":"00000450-0000-4000-8000-000000000001",\
        "isEnabled":true,"name":"Printer offline","trigger":{"wentOffline":{}}},{"conditions":{},\
        "id":"00000450-0000-4000-8000-000000000002","isEnabled":false,"name":"Slow","trigger":{"latencyAbove":{"milliseconds":250}}}]
        """
        let rules = try JSONDecoder().decode([AlertRule].self, from: Data(saved.utf8))
        #expect(rules.count == 2)
        #expect(rules[0].name == "Printer offline")
        #expect(rules[0].trigger == .wentOffline)
        #expect(rules[0].conditions.device == "Office Printer")
        #expect(rules[0].conditions.deviceType == .printer)
        #expect(rules[0].conditions.deviceID == nil)
        #expect(rules[0].minimumDuration == nil)
        #expect(rules[1].trigger == .latencyAbove(milliseconds: 250))
        #expect(rules[1].isEnabled == false)
    }

    @Test func aRuleOnADeviceIDStillMatchesAfterTheDeviceIsRenamed() {
        var evaluator = AlertRuleEvaluator()
        let rule = AlertRule(name: "Offline", trigger: .wentOffline, conditions: AlertRuleConditions(deviceID: nasID))
        let before = evaluator.evaluate([AlertRuleEvent(kind: .wentOffline, subject: nas(named: "Synology DS920"))], rules: [rule])
        // It comes back, is renamed, and goes down again: a new outage.
        _ = evaluator.evaluate([AlertRuleEvent(kind: .cameOnline, subject: nas(named: "Synology DS920"))], rules: [rule])
        let after = evaluator.evaluate([AlertRuleEvent(kind: .wentOffline, subject: nas(named: "Basement NAS"))], rules: [rule])
        #expect(before.map(\.rule.id) == [rule.id])
        #expect(after.map(\.rule.id) == [rule.id])
    }

    @Test func theDeviceIDWinsOverTheDeviceText() {
        let conditions = AlertRuleConditions(device: "Old Name", deviceID: nasID)
        #expect(AlertRuleEngine.conditionsMatch(conditions, nas(named: "New Name")))
        #expect(!AlertRuleEngine.conditionsMatch(conditions, nas(named: "Old Name", id: UUID())), "Another device with the old name")
        #expect(!AlertRuleEngine.conditionsMatch(AlertRuleConditions(deviceID: nasID), AlertRuleSubject(name: "x", ipAddress: "10.0.0.50")),
                "A subject with no known device")
    }

    // MARK: - Minimum duration

    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    @Test func anOfflineRuleWithADurationFiresOnceTheDeviceHasBeenDownThatLong() {
        var evaluator = AlertRuleEvaluator()
        let rule = AlertRule(name: "Down 5 min", trigger: .wentOffline, conditions: AlertRuleConditions(deviceID: nasID), minimumDuration: 300)
        let subject = nas(named: "NAS")
        let checks: [(AlertRuleEvent.Kind, TimeInterval)] = [
            (.wentOffline, 0), (.stillOffline, 120), (.stillOffline, 299), (.stillOffline, 300), (.stillOffline, 420)
        ]
        let fired = checks.map { kind, time in
            evaluator.evaluate([AlertRuleEvent(kind: kind, subject: subject)], rules: [rule], now: at(time)).count
        }
        #expect(fired == [0, 0, 0, 1, 0])
    }

    @Test func comingBackOnlineRestartsTheDurationClock() {
        var evaluator = AlertRuleEvaluator()
        let rule = AlertRule(name: "Down 5 min", trigger: .wentOffline, minimumDuration: 300)
        let subject = nas(named: "NAS")
        let checks: [(AlertRuleEvent.Kind, TimeInterval)] = [
            (.wentOffline, 0), (.stillOffline, 200), (.cameOnline, 250), (.wentOffline, 260), (.stillOffline, 500), (.stillOffline, 560)
        ]
        let fired = checks.map { kind, time in
            evaluator.evaluate([AlertRuleEvent(kind: kind, subject: subject)], rules: [rule], now: at(time)).count
        }
        #expect(fired == [0, 0, 0, 0, 0, 1])
    }

    /// A failed HTTP check (a 503) is unreachable and still has a latency.
    @Test func aLatencyReadingFromAFailedCheckDoesNotRestartTheOfflineClock() {
        var evaluator = AlertRuleEvaluator()
        let rule = AlertRule(name: "Down 5 min", trigger: .wentOffline, minimumDuration: 300)
        let subject = nas(named: "NAS")
        let checks: [(AlertRuleEvent.Kind, TimeInterval)] = [(.wentOffline, 0), (.stillOffline, 150), (.stillOffline, 300), (.stillOffline, 450)]
        let fired = checks.map { kind, time in
            evaluator.evaluate(
                [AlertRuleEvent(kind: kind, subject: subject), AlertRuleEvent(kind: .latency(milliseconds: 40), subject: subject)],
                rules: [rule], now: at(time)
            ).count
        }
        #expect(fired == [0, 0, 1, 0])
    }

    @Test func aScanThatReportsADeviceOfflineCountsFromWhenItWasLastSeen() {
        var evaluator = AlertRuleEvaluator()
        let rule = AlertRule(name: "Down 5 min", trigger: .wentOffline, minimumDuration: 300)
        // Scans report offline only after the grace period, so the device was last seen 15 minutes ago.
        let scanReport = AlertRuleEvent(kind: .wentOffline, subject: nas(named: "NAS"), offlineSince: at(-900))
        #expect(evaluator.evaluate([scanReport], rules: [rule], now: at(0)).count == 1)
        let longer = AlertRule(name: "Down 1 h", trigger: .wentOffline, minimumDuration: 3600)
        var other = AlertRuleEvaluator()
        #expect(other.evaluate([scanReport], rules: [longer], now: at(0)).isEmpty)
    }

    @Test func aStillOfflineCheckNeverFiresARuleWithoutADuration() {
        var evaluator = AlertRuleEvaluator()
        let rule = AlertRule(name: "Offline", trigger: .wentOffline)
        #expect(evaluator.evaluate([AlertRuleEvent(kind: .stillOffline, subject: nas(named: "NAS"))], rules: [rule]).isEmpty)
    }

    @Test func aLatencyRuleWithADurationFiresWhenLatencyStaysHighThatLong() {
        var evaluator = AlertRuleEvaluator()
        let rule = AlertRule(name: "Slow 2 min", trigger: .latencyAbove(milliseconds: 250), minimumDuration: 120)
        let subject = nas(named: "NAS")
        let readings: [(Double, TimeInterval)] = [(300, 0), (310, 60), (100, 90), (300, 100), (320, 200), (330, 220), (340, 400)]
        let fired = readings.map { milliseconds, time in
            evaluator.evaluate([AlertRuleEvent(kind: .latency(milliseconds: milliseconds), subject: subject)], rules: [rule], now: at(time)).count
        }
        #expect(fired == [0, 0, 0, 0, 0, 1, 0])
    }

    @Test func endingATargetsEpisodesRestartsItsClockAndLeavesScanTimedOnesAlone() {
        var evaluator = AlertRuleEvaluator()
        let rule = AlertRule(name: "Slow 2 min", trigger: .latencyAbove(milliseconds: 250), minimumDuration: 120)
        let offline = AlertRule(name: "Down 5 min", trigger: .wentOffline, minimumDuration: 300)
        var target = nas(named: "NAS")
        target.monitoredTargetID = UUID()
        let high = AlertRuleEvent(kind: .latency(milliseconds: 300), subject: target)
        // Another device, timed by scans: no target checks it.
        let scanned = AlertRuleSubject(name: "Printer", ipAddress: "10.0.0.40", macAddress: "AA:BB:CC:00:00:40", deviceID: UUID())
        #expect(evaluator.evaluate([high], rules: [rule, offline], now: at(0)).isEmpty)
        #expect(evaluator.evaluate([AlertRuleEvent(kind: .wentOffline, subject: scanned)], rules: [rule, offline], now: at(0)).isEmpty)

        evaluator.endMonitoredTargetEpisodes()

        // Ten unchecked minutes later, one high reading starts a new clock.
        #expect(evaluator.evaluate([high], rules: [rule, offline], now: at(600)).isEmpty)
        #expect(evaluator.evaluate([high], rules: [rule, offline], now: at(720)).map(\.rule.name) == ["Slow 2 min"])
        // The scan-timed outage kept its start.
        let still = AlertRuleEvent(kind: .stillOffline, subject: scanned)
        #expect(evaluator.evaluate([still], rules: [rule, offline], now: at(730)).map(\.rule.name) == ["Down 5 min"])
    }

    @Test func changingARulesDurationForgetsItsTimers() {
        var evaluator = AlertRuleEvaluator()
        var rule = AlertRule(name: "Down", trigger: .wentOffline, minimumDuration: 300)
        let subject = nas(named: "NAS")
        _ = evaluator.evaluate([AlertRuleEvent(kind: .wentOffline, subject: subject)], rules: [rule], now: at(0))
        rule.minimumDuration = 600
        // The clock restarts at the first check after the change.
        #expect(evaluator.evaluate([AlertRuleEvent(kind: .stillOffline, subject: subject)], rules: [rule], now: at(400)).isEmpty)
        #expect(evaluator.evaluate([AlertRuleEvent(kind: .stillOffline, subject: subject)], rules: [rule], now: at(900)).isEmpty)
        #expect(evaluator.evaluate([AlertRuleEvent(kind: .stillOffline, subject: subject)], rules: [rule], now: at(1000)).count == 1)
    }

    // MARK: - One outage, one alert (#450 review)

    private func targetSubject(_ target: UUID) -> AlertRuleSubject {
        var subject = nas(named: "NAS")
        subject.monitoredTargetID = target
        return subject
    }

    @Test func aTargetAndAScanReportingTheSameOutageAlertOnce() {
        var evaluator = AlertRuleEvaluator()
        let rule = AlertRule(name: "Down 5 min", trigger: .wentOffline, conditions: AlertRuleConditions(deviceID: nasID), minimumDuration: 300)
        let target = targetSubject(UUID())
        var fired: [String] = []
        func run(_ kind: AlertRuleEvent.Kind, _ subject: AlertRuleSubject, at time: TimeInterval, since: Date? = nil) {
            let matches = evaluator.evaluate([AlertRuleEvent(kind: kind, subject: subject, offlineSince: since)], rules: [rule], now: at(time))
            fired += matches.map { $0.event.subject.monitoredTargetID == nil ? "scan" : "target" }
        }
        run(.wentOffline, target, at: 0)
        run(.stillOffline, target, at: 300)
        // The scan's grace period ends later in the same outage.
        run(.wentOffline, nas(named: "NAS"), at: 900, since: at(0))
        run(.stillOffline, target, at: 930)
        #expect(fired == ["target"])
    }

    @Test func withoutATargetTheScanStillTimesTheOutage() {
        var evaluator = AlertRuleEvaluator()
        let rule = AlertRule(name: "Down 5 min", trigger: .wentOffline, conditions: AlertRuleConditions(deviceID: nasID), minimumDuration: 300)
        let report = AlertRuleEvent(kind: .wentOffline, subject: nas(named: "NAS"), offlineSince: at(-900))
        #expect(evaluator.evaluate([report], rules: [rule], now: at(0)).count == 1)
    }

    @Test func onceMonitoringStopsScansTimeTheDeviceAgain() {
        var evaluator = AlertRuleEvaluator()
        let rule = AlertRule(name: "Down 5 min", trigger: .wentOffline, conditions: AlertRuleConditions(deviceID: nasID), minimumDuration: 300)
        _ = evaluator.evaluate([AlertRuleEvent(kind: .latency(milliseconds: 5), subject: targetSubject(UUID()))], rules: [rule], now: at(0))
        let report = AlertRuleEvent(kind: .wentOffline, subject: nas(named: "NAS"), offlineSince: at(100))
        #expect(evaluator.evaluate([report], rules: [rule], now: at(1000)).isEmpty, "A target checks the NAS")
        evaluator.endMonitoredTargetEpisodes()
        #expect(evaluator.evaluate([report], rules: [rule], now: at(1000)).count == 1)
    }

    /// A rule that names the device by text matches the scan's device name but not a target with
    /// another name. No target times that rule, so the scan's report must still fire it.
    @Test func aTargetThatDoesNotMatchARuleLeavesItsScanReportsAlone() {
        var evaluator = AlertRuleEvaluator()
        let byName = AlertRule(name: "Down 5 min", trigger: .wentOffline, conditions: AlertRuleConditions(device: "Office NAS"),
                               minimumDuration: 300)
        let byID = AlertRule(name: "Down 5 min by ID", trigger: .wentOffline, conditions: AlertRuleConditions(deviceID: nasID),
                             minimumDuration: 300)
        var target = targetSubject(UUID())
        target.name = "NAS ping"
        _ = evaluator.evaluate([AlertRuleEvent(kind: .wentOffline, subject: target)], rules: [byName, byID], now: at(0))
        let report = AlertRuleEvent(kind: .wentOffline, subject: nas(named: "Office NAS"), offlineSince: at(0))
        let fired = evaluator.evaluate([report], rules: [byName, byID], now: at(900))
        #expect(fired.map(\.rule.name) == ["Down 5 min"], "The target times only the rule it matches")
    }

    /// Ping and HTTP targets on one device keep their own clocks: one recovering doesn't end the other's outage.
    @Test func twoTargetsOnOneDeviceKeepSeparateOutages() {
        var evaluator = AlertRuleEvaluator()
        let rule = AlertRule(name: "Down 5 min", trigger: .wentOffline, conditions: AlertRuleConditions(deviceID: nasID), minimumDuration: 300)
        let ping = targetSubject(UUID())
        let http = targetSubject(UUID())
        _ = evaluator.evaluate([AlertRuleEvent(kind: .wentOffline, subject: ping), AlertRuleEvent(kind: .wentOffline, subject: http)],
                               rules: [rule], now: at(0))
        _ = evaluator.evaluate([AlertRuleEvent(kind: .cameOnline, subject: http)], rules: [rule], now: at(100))
        let fired = evaluator.evaluate([AlertRuleEvent(kind: .stillOffline, subject: ping)], rules: [rule], now: at(300))
        #expect(fired.map(\.event.subject.monitoredTargetID) == [ping.monitoredTargetID])
    }

    // MARK: - #574 review

    /// "Tell me when the NAS goes offline" (no duration) with its offered target: the target's
    /// down and the scan's later report are one outage.
    @Test func aRuleWithoutADurationAlertsOnceForATargetAndAScan() {
        var evaluator = AlertRuleEvaluator()
        let offline = AlertRule(name: "Offline", trigger: .wentOffline, conditions: AlertRuleConditions(deviceID: nasID))
        let online = AlertRule(name: "Back", trigger: .cameOnline, conditions: AlertRuleConditions(deviceID: nasID))
        let target = targetSubject(UUID())
        var fired: [String] = []
        func run(_ kind: AlertRuleEvent.Kind, _ subject: AlertRuleSubject) {
            fired += evaluator.evaluate([AlertRuleEvent(kind: kind, subject: subject)], rules: [offline, online], now: at(0))
                .map { "\($0.rule.name)/\($0.event.subject.monitoredTargetID == nil ? "scan" : "target")" }
        }
        run(.wentOffline, target)
        run(.wentOffline, nas(named: "NAS"))
        run(.cameOnline, target)
        run(.cameOnline, nas(named: "NAS"))
        #expect(fired == ["Offline/target", "Back/target"])
    }

    /// A manual "offline 30 min" rule on storage devices. Its target is deleted while monitoring
    /// runs: scans time the NAS again instead of staying silenced.
    @Test func aDeletedTargetStopsSilencingScanReports() {
        var evaluator = AlertRuleEvaluator()
        let manual = AlertRule(name: "Storage down", trigger: .wentOffline, conditions: AlertRuleConditions(deviceType: .storage),
                               minimumDuration: 1800)
        let targetID = UUID()
        _ = evaluator.evaluate([AlertRuleEvent(kind: .latency(milliseconds: 4), subject: targetSubject(targetID))], rules: [manual], now: at(0))
        let report = AlertRuleEvent(kind: .wentOffline, subject: nas(named: "NAS"), offlineSince: at(0))
        #expect(evaluator.evaluate([report], rules: [manual], now: at(2000)).isEmpty, "The target covers the NAS")

        evaluator.retainTargets([])

        #expect(evaluator.evaluate([report], rules: [manual], now: at(2000)).map(\.rule.name) == ["Storage down"])
    }

    @Test func aTargetCoversOnlyWhatItsLatestCheckMatched() {
        var evaluator = AlertRuleEvaluator()
        let rule = AlertRule(name: "Down", trigger: .wentOffline, conditions: AlertRuleConditions(deviceID: nasID))
        let targetID = UUID()
        _ = evaluator.evaluate([AlertRuleEvent(kind: .latency(milliseconds: 4), subject: targetSubject(targetID))], rules: [rule], now: at(0))
        // Re-addressed: the same target now checks a device with no identity here.
        let elsewhere = AlertRuleSubject(name: "x", ipAddress: "10.0.0.99", monitoredTargetID: targetID)
        _ = evaluator.evaluate([AlertRuleEvent(kind: .latency(milliseconds: 4), subject: elsewhere)], rules: [rule], now: at(10))
        #expect(evaluator.evaluate([AlertRuleEvent(kind: .wentOffline, subject: nas(named: "NAS"))], rules: [rule], now: at(20)).count == 1)
    }

    @Test func retainingTargetsKeepsTheActiveOnesOutages() {
        var evaluator = AlertRuleEvaluator()
        let rule = AlertRule(name: "Down 5 min", trigger: .wentOffline, conditions: AlertRuleConditions(deviceID: nasID), minimumDuration: 300)
        let kept = UUID()
        _ = evaluator.evaluate([AlertRuleEvent(kind: .wentOffline, subject: targetSubject(kept))], rules: [rule], now: at(0))
        evaluator.retainTargets([kept])
        #expect(evaluator.evaluate([AlertRuleEvent(kind: .stillOffline, subject: targetSubject(kept))], rules: [rule], now: at(300)).count == 1)
    }

    // MARK: - #574 Devin review

    /// A scan alerts for the outage before monitoring starts; the target's first checks report the
    /// same outage. One alert until the NAS comes back, then the next outage alerts again.
    @Test func anOutageAlertsOnceAcrossMonitoringStarting() {
        var evaluator = AlertRuleEvaluator()
        let offline = AlertRule(name: "Offline", trigger: .wentOffline, conditions: AlertRuleConditions(deviceID: nasID))
        let timed = AlertRule(name: "Down 5 min", trigger: .wentOffline, conditions: AlertRuleConditions(deviceID: nasID), minimumDuration: 300)
        let rules = [offline, timed]
        let target = targetSubject(UUID())
        var fired: [String] = []
        func run(_ kind: AlertRuleEvent.Kind, _ subject: AlertRuleSubject, at time: TimeInterval, since: Date? = nil) {
            fired += evaluator.evaluate([AlertRuleEvent(kind: kind, subject: subject, offlineSince: since)], rules: rules, now: at(time))
                .map { "\($0.rule.name)@\(Int(time))" }
        }
        run(.wentOffline, nas(named: "NAS"), at: 0, since: at(-900))
        // Monitoring starts: the target's first check is a down.
        run(.wentOffline, target, at: 10)
        run(.stillOffline, target, at: 400)
        #expect(fired == ["Offline@0", "Down 5 min@0"])

        run(.cameOnline, target, at: 500)
        run(.wentOffline, target, at: 600)
        run(.stillOffline, target, at: 900)
        #expect(fired == ["Offline@0", "Down 5 min@0", "Offline@600", "Down 5 min@900"])
    }

    // MARK: - #576

    /// "Tell me when the NAS goes offline" (no duration) with its target, as production reports it.
    /// The NAS goes down and another device takes its address, so the target never fails: it
    /// reports the NAS still offline (`addressTaken`). That alerts, once. The NAS comes back: the
    /// scan sees it (the target never went down, so it reports no recovery). Its next outage is a
    /// new one and alerts again (#576, PR #684 review).
    @Test func aRuleWithoutADurationAlertsWhenTheTargetOnlyEverReportsTheDeviceStillOffline() {
        var evaluator = AlertRuleEvaluator()
        let offline = AlertRule(name: "Offline", trigger: .wentOffline, conditions: AlertRuleConditions(deviceID: nasID))
        let target = targetSubject(UUID())
        var fired: [String] = []
        func run(_ kind: AlertRuleEvent.Kind, _ subject: AlertRuleSubject, at time: TimeInterval, since: Date? = nil, taken: Bool = false) {
            var event = AlertRuleEvent(kind: kind, subject: subject, offlineSince: since)
            event.addressTaken = taken
            fired += evaluator.evaluate([event], rules: [offline], now: at(time))
                .map { "\($0.event.subject.monitoredTargetID == nil ? "scan" : "target")@\(Int(time))" }
        }
        run(.latency(milliseconds: 4), target, at: 0)
        run(.wentOffline, nas(named: "NAS"), at: 900, since: at(100))
        run(.stillOffline, target, at: 960, taken: true)
        run(.stillOffline, target, at: 1020, taken: true)
        #expect(fired == ["target@960"])
        // Back: the scan sees it and the target's check is answered by the NAS again.
        run(.cameOnline, nas(named: "NAS"), at: 1100)
        run(.latency(milliseconds: 4), target, at: 1110)
        // Down again, for real: the target's check fails.
        run(.wentOffline, target, at: 1200)
        run(.stillOffline, target, at: 1260)
        #expect(fired == ["target@960", "target@1200"])
    }

    /// PR #684 review: a scan recovery held because the target was failing for the NAS, then the
    /// target is deleted (or monitoring stops). No target recovery will ever come, so the held
    /// recovery ends the outage then: the NAS's next outage alerts.
    @Test func aHeldRecoveryEndsTheOutageWhenItsTargetGoesAway() {
        for stop in ["retain", "end"] {
            var evaluator = AlertRuleEvaluator()
            let offline = AlertRule(name: "Offline", trigger: .wentOffline, conditions: AlertRuleConditions(deviceID: nasID))
            let target = targetSubject(UUID())
            var fired: [Int] = []
            func run(_ kind: AlertRuleEvent.Kind, _ subject: AlertRuleSubject, at time: TimeInterval) {
                fired += evaluator.evaluate([AlertRuleEvent(kind: kind, subject: subject)], rules: [offline], now: at(time)).map { _ in Int(time) }
            }
            run(.latency(milliseconds: 4), target, at: 0)
            run(.wentOffline, target, at: 60)
            run(.cameOnline, nas(named: "NAS"), at: 120)
            #expect(fired == [60], "\(stop): the held recovery is the same outage")
            if stop == "retain" {
                evaluator.retainTargets([])
            } else {
                evaluator.endMonitoredTargetEpisodes()
            }
            run(.wentOffline, nas(named: "NAS"), at: 900)
            #expect(fired == [60, 900], "\(stop): the next outage alerts")
        }
    }

    /// The target times the outage; a scan sees the NAS back (one service answers) while the
    /// target still fails. The target's next still-offline check is the same outage: no second
    /// alert. The outage ends with the target's own recovery.
    @Test func aScanRecoveryTheTargetCoversDoesNotEndItsOutage() {
        var evaluator = AlertRuleEvaluator()
        let offline = AlertRule(name: "Offline", trigger: .wentOffline, conditions: AlertRuleConditions(deviceID: nasID))
        let target = targetSubject(UUID())
        var fired: [String] = []
        func run(_ kind: AlertRuleEvent.Kind, _ subject: AlertRuleSubject, at time: TimeInterval) {
            fired += evaluator.evaluate([AlertRuleEvent(kind: kind, subject: subject)], rules: [offline], now: at(time))
                .map { "\($0.event.subject.monitoredTargetID == nil ? "scan" : "target")@\(Int(time))" }
        }
        run(.wentOffline, target, at: 0)
        run(.cameOnline, nas(named: "NAS"), at: 60)
        run(.stillOffline, target, at: 120)
        #expect(fired == ["target@0"])
        run(.cameOnline, target, at: 180)
        run(.wentOffline, target, at: 240)
        #expect(fired == ["target@0", "target@240"])
    }

    /// A target with no device row has no outage to remember, so its still-offline checks never
    /// alert a rule without a duration (its down already did).
    @Test func aStillOfflineCheckOfATargetWithoutADeviceNeverFiresARuleWithoutADuration() {
        var evaluator = AlertRuleEvaluator()
        let rule = AlertRule(name: "Offline", trigger: .wentOffline)
        let unknown = AlertRuleSubject(name: "Router ping", ipAddress: "10.0.0.1", monitoredTargetID: UUID())
        #expect(evaluator.evaluate([AlertRuleEvent(kind: .wentOffline, subject: unknown)], rules: [rule], now: at(0)).count == 1)
        #expect(evaluator.evaluate([AlertRuleEvent(kind: .stillOffline, subject: unknown)], rules: [rule], now: at(60)).isEmpty)
        #expect(evaluator.evaluate([AlertRuleEvent(kind: .stillOffline, subject: unknown)], rules: [rule], now: at(120)).isEmpty)
    }
}
