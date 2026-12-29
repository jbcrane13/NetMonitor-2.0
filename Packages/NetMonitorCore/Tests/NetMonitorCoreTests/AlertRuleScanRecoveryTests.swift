import Foundation
import Testing
@testable import NetMonitorCore

/// A rule that matches a monitored device only once it is back, such as one for its new address, hears of
/// the recovery from the scan. The target's own recovery is the same one (#1059).
@Suite("Alert rules: a recovery a scan alerted for")
struct AlertRuleScanRecoveryTests {
    private let nas = UUID()
    private let tv = UUID()
    private let nasTarget = UUID()
    private let tvTarget = UUID()
    private let addressBack = AlertRule(name: "B back", trigger: .cameOnline, conditions: AlertRuleConditions(device: "192.0.2.50"))
    private let anyBack = AlertRule(name: "Any back", trigger: .cameOnline)

    private func report(_ kind: AlertRuleEvent.Kind, _ device: UUID, at address: String, by target: UUID? = nil) -> [AlertRuleEvent] {
        [AlertRuleEvent(kind: kind, subject: AlertRuleSubject(name: nil, ipAddress: address, deviceID: device, monitoredTargetID: target))]
    }

    @Test func theTargetsRecoveryDoesNotAlertAgain() {
        var evaluator = AlertRuleEvaluator()
        let reports = [
            report(.wentOffline, nas, at: "192.0.2.40", by: nasTarget),
            report(.cameOnline, nas, at: "192.0.2.50"),
            report(.cameOnline, nas, at: "192.0.2.50", by: nasTarget),
            // The next outage is a new one.
            report(.wentOffline, nas, at: "192.0.2.50", by: nasTarget),
            report(.cameOnline, nas, at: "192.0.2.50", by: nasTarget)
        ]
        #expect(reports.map { evaluator.evaluate($0, rules: [addressBack]).count } == [0, 1, 0, 0, 1])
    }

    @Test func aFailedCheckAfterTheScanMakesTheTargetsRecoveryNews() {
        var evaluator = AlertRuleEvaluator()
        let reports = [
            report(.wentOffline, nas, at: "192.0.2.40", by: nasTarget),
            report(.cameOnline, nas, at: "192.0.2.50"),
            report(.stillOffline, nas, at: "192.0.2.50", by: nasTarget),
            report(.cameOnline, nas, at: "192.0.2.50", by: nasTarget)
        ]
        #expect(reports.map { evaluator.evaluate($0, rules: [addressBack]).count } == [0, 1, 0, 1])
    }

    @Test func anotherDevicesRecoveryStillAlerts() {
        var evaluator = AlertRuleEvaluator()
        _ = evaluator.evaluate(report(.wentOffline, nas, at: "192.0.2.40", by: nasTarget), rules: [])
        _ = evaluator.evaluate(report(.wentOffline, tv, at: "192.0.2.60", by: tvTarget), rules: [])
        // The rule is added while both are down.
        let reports = [
            report(.cameOnline, nas, at: "192.0.2.50"),
            report(.cameOnline, tv, at: "192.0.2.60", by: tvTarget),
            report(.cameOnline, nas, at: "192.0.2.50", by: nasTarget)
        ]
        #expect(reports.map { evaluator.evaluate($0, rules: [anyBack]).count } == [1, 1, 0])
    }
}
