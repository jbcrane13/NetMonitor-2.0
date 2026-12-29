import Foundation

// MARK: - Rule model (#394)

/// What starts a rule.
public enum AlertRuleTrigger: Codable, Sendable, Equatable, Hashable {
    case cameOnline
    case wentOffline
    case firstSeen
    /// Latency rose above `milliseconds`. Fires when it crosses, not on every high reading.
    case latencyAbove(milliseconds: Double)
}

/// Optional filters; every one that is set must match. Unset means "any".
public struct AlertRuleConditions: Codable, Sendable, Equatable, Hashable {
    /// A specific device: its IP address, MAC address or name (case-insensitive, exact).
    public var device: String?
    public var deviceType: DeviceType?
    /// Part of the maker's name, case-insensitive.
    public var maker: String?
    /// A network profile ID.
    public var networkID: UUID?
    /// A specific device by its stable identity (`LocalDevice.id`), so a rename doesn't break the
    /// rule (#450). When set, it is used instead of `device`.
    public var deviceID: UUID?

    public init(
        device: String? = nil,
        deviceType: DeviceType? = nil,
        maker: String? = nil,
        networkID: UUID? = nil,
        deviceID: UUID? = nil
    ) {
        self.device = device
        self.deviceType = deviceType
        self.maker = maker
        self.networkID = networkID
        self.deviceID = deviceID
    }
}

/// "When <trigger> and <conditions>, send a notification."
public struct AlertRule: Codable, Sendable, Equatable, Identifiable, Hashable {
    public var id: UUID
    public var name: String
    public var isEnabled: Bool
    public var trigger: AlertRuleTrigger
    public var conditions: AlertRuleConditions
    /// For `wentOffline` and `latencyAbove`: how long, in seconds, the condition must last before
    /// the rule fires (#450). Nil fires at once.
    public var minimumDuration: TimeInterval?

    public init(
        id: UUID = UUID(),
        name: String,
        isEnabled: Bool = true,
        trigger: AlertRuleTrigger,
        conditions: AlertRuleConditions = AlertRuleConditions(),
        minimumDuration: TimeInterval? = nil
    ) {
        self.id = id
        self.name = name
        self.isEnabled = isEnabled
        self.trigger = trigger
        self.conditions = conditions
        self.minimumDuration = minimumDuration
    }
}

// MARK: - Events

/// The device or monitored target an event is about.
public struct AlertRuleSubject: Sendable, Equatable {
    public var name: String?
    public var ipAddress: String
    public var macAddress: String?
    public var deviceType: DeviceType?
    public var maker: String?
    public var networkID: UUID?
    /// The saved device row's stable identity (`LocalDevice.id`), when the subject has one.
    public var deviceID: UUID?
    /// The monitoring target whose check this is; nil for a scan's report (#450).
    public var monitoredTargetID: UUID?
    /// When the row is one interface of a device group (#594): the group, and every member row's
    /// ID, so a rule naming any member matches and an outage is one per device.
    public var deviceGroupID: UUID?
    public var groupMemberIDs: Set<UUID> = []
    /// The device's other interfaces that are online now (#615 review): while any is, the device
    /// is online, so this interface going offline is not the device going offline, and this one
    /// coming back is not the device coming back, unless they came back in the same scan.
    public var onlineInterfaceIDs: Set<UUID> = []

    /// The device the subject is, across its interfaces: its group, else its row.
    public var deviceKey: UUID? { deviceGroupID ?? deviceID }

    /// Every identity the device answers to now: its key, its row and its members' rows. An
    /// outage recorded under any of them is this device's, across grouping and separating (#619).
    var identities: Set<UUID> {
        groupMemberIDs.union([deviceGroupID, deviceID].compactMap(\.self))
    }

    public init(
        name: String?,
        ipAddress: String,
        macAddress: String? = nil,
        deviceType: DeviceType? = nil,
        maker: String? = nil,
        networkID: UUID? = nil,
        deviceID: UUID? = nil,
        monitoredTargetID: UUID? = nil
    ) {
        self.name = name
        self.ipAddress = ipAddress
        self.macAddress = macAddress
        self.deviceType = deviceType
        self.maker = maker
        self.networkID = networkID
        self.deviceID = deviceID
        self.monitoredTargetID = monitoredTargetID
    }

    /// Identifies the subject across events, for latency crossing.
    public var key: String {
        if let monitoredTargetID {
            return "target:\(monitoredTargetID.uuidString)"
        }
        if let deviceGroupID {
            return "group:\(deviceGroupID.uuidString)"
        }
        if let macAddress, !macAddress.isEmpty {
            return "mac:\(macAddress.uppercased())"
        }
        return "ip:\(ipAddress)"
    }

    public var displayName: String {
        if let name, !name.isEmpty {
            return name
        }
        return ipAddress
    }
}

/// Something that happened, which rules are checked against.
public struct AlertRuleEvent: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case cameOnline
        case wentOffline
        /// A check found the subject still down. Only rules with a minimum duration use it (#450).
        case stillOffline
        case firstSeen
        case latency(milliseconds: Double)
    }

    public var kind: Kind
    public var subject: AlertRuleSubject
    /// For `wentOffline`: when the subject was last known up, if earlier than the event. A scan
    /// reports a device offline only after its grace period, so it has been down since then.
    public var offlineSince: Date?
    /// For a monitoring target's `stillOffline`: the target's check was answered, but by another
    /// device that took the subject's address, so the subject is still down and the target isn't
    /// failing (#576).
    public var addressTaken = false

    public init(kind: Kind, subject: AlertRuleSubject, offlineSince: Date? = nil) {
        self.kind = kind
        self.subject = subject
        self.offlineSince = offlineSince
    }
}

// MARK: - Engine

public enum AlertRuleEngine {
    /// Whether `rule`'s conditions accept `event` (#615 review): a device is judged by every
    /// interface. An offline report of one interface while another is online matches no rule; nor
    /// does a back-online report while another interface was already online, one that isn't
    /// among `backOnline` (the rows reported back online in the same batch). The trigger isn't
    /// checked here.
    public static func conditionsMatch(
        _ conditions: AlertRuleConditions, _ event: AlertRuleEvent, backOnline: Set<UUID> = []
    ) -> Bool {
        switch event.kind {
        case .wentOffline, .stillOffline:
            if !event.subject.onlineInterfaceIDs.isEmpty {
                return false
            }
        case .cameOnline:
            if !event.subject.onlineInterfaceIDs.subtracting(backOnline).isEmpty {
                return false
            }
        case .firstSeen, .latency:
            break
        }
        return conditionsMatch(conditions, event.subject)
    }

    /// Whether `rule`'s conditions accept `subject`. The trigger isn't checked here.
    public static func conditionsMatch(_ conditions: AlertRuleConditions, _ subject: AlertRuleSubject) -> Bool {
        if let deviceID = conditions.deviceID {
            guard subject.deviceID == deviceID || subject.groupMemberIDs.contains(deviceID) else { return false }
        } else if let device = trimmed(conditions.device) {
            let candidates = [subject.ipAddress, subject.macAddress, subject.name].compactMap { $0 }
            guard candidates.contains(where: { $0.caseInsensitiveCompare(device) == .orderedSame }) else { return false }
        }
        if let deviceType = conditions.deviceType, subject.deviceType != deviceType {
            return false
        }
        if let maker = trimmed(conditions.maker) {
            guard let subjectMaker = subject.maker, subjectMaker.localizedCaseInsensitiveContains(maker) else { return false }
        }
        if let networkID = conditions.networkID, subject.networkID != networkID {
            return false
        }
        return true
    }

    /// Whether a non-latency event's kind is what `trigger` waits for.
    static func triggerMatches(_ trigger: AlertRuleTrigger, _ kind: AlertRuleEvent.Kind) -> Bool {
        switch (trigger, kind) {
        case (.cameOnline, .cameOnline), (.wentOffline, .wentOffline), (.firstSeen, .firstSeen):
            true
        default:
            false
        }
    }

    private static func trimmed(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        return value
    }
}

/// Checks events against rules and remembers which latency rules are above their
/// threshold, so a latency rule fires once when latency crosses it, not on every reading.
///
/// A rule with a minimum duration (#450) fires once its condition has lasted that long: from
/// going offline (or `offlineSince`) through `stillOffline` checks, or from the first reading
/// above the threshold through readings that stay above it. It fires once per episode.
public struct AlertRuleEvaluator: Sendable {
    public struct Match: Sendable, Equatable {
        public var rule: AlertRule
        public var event: AlertRuleEvent
    }

    /// One rule's state for one subject.
    private struct StateKey: Hashable {
        var rule: UUID
        var subject: String
        /// Set when the subject is a monitoring target, so its state can end with monitoring.
        var target: UUID?

        init(_ rule: AlertRule, _ subject: AlertRuleSubject) {
            self.rule = rule.id
            self.subject = subject.key
            target = subject.monitoredTargetID
        }
    }

    private var aboveThreshold: Set<StateKey> = []
    /// When each duration rule's condition started, per subject.
    private var conditionSince: [StateKey: Date] = [:]
    /// Duration rules that already fired for the current episode, per subject.
    private var firedEpisodes: Set<StateKey> = []
    /// The rules each monitoring target's latest check matched, with the device it checked. While
    /// a target covers a rule and device, it reports that device's outages and recoveries for the
    /// rule, and scan reports about them are ignored, so one outage alerts once. A target's
    /// entries follow its latest check and end with it (`retainTargets`, monitoring stopping).
    private var targetTimed: Set<TargetTimed> = []
    /// Monitoring targets whose latest check failed for their device: down, not answered by
    /// another device that took its address (#576).
    private var failingTargets: Set<UUID> = []
    /// Outages a scan saw recover while a failing target held them (#576): when that target goes
    /// away, no target recovery will come, so the scan's recovery ends them then.
    private var heldRecoveries: Set<RuleDevice> = []

    /// Online rules a scan alerted for while a target was failing (#1059). That target's next check
    /// ends the same outage, so its recovery doesn't alert for them again.
    private var scanRecoveries: Set<TargetTimed> = []

    /// Offline rules that already alerted for a device's current outage, by rule and device. A
    /// device's outage alerts once, whichever of a scan or a target reported it first, until the
    /// device comes back (#574 review: a scan alert, then monitoring starts).
    /// Each outage keeps every identity the device had when it alerted (its group, row and member
    /// rows), so a recovery or another outage under a later identity, after grouping or separating,
    /// is recognised as the same device (#619 review).
    private var alertedOutages: [RuleDevice: Set<UUID>] = [:]

    private struct RuleDevice: Hashable {
        var rule: UUID
        var device: UUID
    }

    private struct TargetTimed: Hashable {
        var rule: UUID
        var device: UUID
        var target: UUID
    }

    /// Each rule's trigger and conditions when its state was recorded; a change clears it.
    private var definitions: [UUID: Definition] = [:]

    private struct Definition: Equatable {
        var trigger: AlertRuleTrigger
        var conditions: AlertRuleConditions
        var minimumDuration: TimeInterval?
    }

    public init() {}

    public mutating func evaluate(_ events: [AlertRuleEvent], rules: [AlertRule], now: Date = Date()) -> [Match] {
        resetChangedRules(rules)
        for target in Set(events.compactMap(\.subject.monitoredTargetID)) {
            targetTimed = targetTimed.filter { $0.target != target }
            let failed = events.contains { event in
                event.subject.monitoredTargetID == target && [.wentOffline, .stillOffline].contains(event.kind) && !event.addressTaken
            }
            if failed {
                failingTargets.insert(target)
            } else {
                failingTargets.remove(target)
            }
        }
        // Rows reported back online in this batch: interfaces of one device coming back together are
        // the device coming back (#615 review).
        let backOnline = Set(events.filter { $0.kind == .cameOnline }.compactMap(\.subject.deviceID))
        for event in events {
            guard let target = event.subject.monitoredTargetID, let device = event.subject.deviceKey else { continue }
            for rule in rules where rule.isEnabled && AlertRuleEngine.conditionsMatch(rule.conditions, event, backOnline: backOnline) {
                targetTimed.insert(TargetTimed(rule: rule.id, device: device, target: target))
            }
        }
        var matches: [Match] = []
        let checked = Set(events.compactMap(\.subject.monitoredTargetID))
        var recovered = Set(scanRecoveries.filter { checked.contains($0.target) }.map { RuleDevice(rule: $0.rule, device: $0.device) })
        scanRecoveries = scanRecoveries.filter { !checked.contains($0.target) }
        for event in events {
            if event.kind == .cameOnline {
                // The first sign the device is back ends its outage (#576): the target's recovery, or
                // the scan seeing it, unless a target is failing for it right now (one service back
                // while the target's check still fails is the same outage).
                let identities = event.subject.identities
                alertedOutages = alertedOutages.filter { outage in
                    guard !outage.value.isDisjoint(with: identities) else { return true }
                    guard isHeldByFailingTarget(outage.key.rule, event) else { return false }
                    heldRecoveries.insert(outage.key)
                    return true
                }
            }
            for rule in rules where rule.isEnabled && AlertRuleEngine.conditionsMatch(rule.conditions, event, backOnline: backOnline) {
                // One recovery alert per device per batch, however many of its interfaces came back.
                if event.kind == .cameOnline, let device = event.subject.deviceKey,
                   !recovered.insert(RuleDevice(rule: rule.id, device: device)).inserted {
                    continue
                }
                if shouldFire(rule, for: event, now: now), isFirstAlertOfOutage(rule, event) {
                    matches.append(Match(rule: rule, event: event))
                    recordScanRecovery(rule, event)
                }
            }
        }
        return matches
    }

    /// Forgets everything about monitoring targets not in `active`: deleted, turned off or no longer
    /// checked. Their outages stop counting and scans report their devices again.
    public mutating func retainTargets(_ active: Set<UUID>) {
        targetTimed = targetTimed.filter { active.contains($0.target) }
        failingTargets = failingTargets.filter(active.contains)
        scanRecoveries = scanRecoveries.filter { active.contains($0.target) }
        conditionSince = conditionSince.filter { $0.key.target.map(active.contains) ?? true }
        firedEpisodes = firedEpisodes.filter { $0.target.map(active.contains) ?? true }
        aboveThreshold = aboveThreshold.filter { $0.target.map(active.contains) ?? true }
        releaseHeldRecoveries()
    }

    /// Monitoring stopped: forgets the monitoring targets' duration timers, since time when
    /// nothing was checked doesn't count toward a duration, and lets scans time outages again.
    public mutating func endMonitoredTargetEpisodes() {
        conditionSince = conditionSince.filter { $0.key.target == nil }
        firedEpisodes = firedEpisodes.filter { $0.target == nil }
        targetTimed = []
        failingTargets = []
        scanRecoveries = []
        releaseHeldRecoveries()
    }

    /// Ends each held outage no failing target holds any more.
    private mutating func releaseHeldRecoveries() {
        for key in heldRecoveries {
            let identities = alertedOutages[key] ?? []
            let held = targetTimed.contains { $0.rule == key.rule && identities.contains($0.device) && failingTargets.contains($0.target) }
            if !held {
                alertedOutages[key] = nil
                heldRecoveries.remove(key)
            }
        }
    }

    /// Forgets crossing and duration state for rules whose definition changed, or that were deleted.
    private mutating func resetChangedRules(_ rules: [AlertRule]) {
        var current: [UUID: Definition] = [:]
        for rule in rules {
            current[rule.id] = Definition(trigger: rule.trigger, conditions: rule.conditions, minimumDuration: rule.minimumDuration)
        }
        let changed = Set(definitions.compactMap { id, definition in current[id] == definition ? nil : id })
        if !changed.isEmpty {
            aboveThreshold = aboveThreshold.filter { !changed.contains($0.rule) }
            conditionSince = conditionSince.filter { !changed.contains($0.key.rule) }
            firedEpisodes = firedEpisodes.filter { !changed.contains($0.rule) }
            alertedOutages = alertedOutages.filter { !changed.contains($0.key.rule) }
            heldRecoveries = heldRecoveries.filter { !changed.contains($0.rule) }
            targetTimed = targetTimed.filter { !changed.contains($0.rule) }
            scanRecoveries = scanRecoveries.filter { !changed.contains($0.rule) }
        }
        definitions = current
    }

    /// False for an offline rule that already alerted for this device's outage.
    private mutating func isFirstAlertOfOutage(_ rule: AlertRule, _ event: AlertRuleEvent) -> Bool {
        guard rule.trigger == .wentOffline, let device = event.subject.deviceKey else { return true }
        let identities = event.subject.identities
        guard !alertedOutages.contains(where: { $0.key.rule == rule.id && !$0.value.isDisjoint(with: identities) }) else { return false }
        alertedOutages[RuleDevice(rule: rule.id, device: device)] = identities
        heldRecoveries.remove(RuleDevice(rule: rule.id, device: device))
        return true
    }

    private mutating func recordScanRecovery(_ rule: AlertRule, _ event: AlertRuleEvent) {
        guard event.kind == .cameOnline, event.subject.monitoredTargetID == nil, let device = event.subject.deviceKey else { return }
        scanRecoveries.formUnion(failingTargets.map { TargetTimed(rule: rule.id, device: device, target: $0) })
    }

    /// A scan's offline, still-offline or online report about a device a target covers for `rule`:
    /// the target reports that state change itself.
    private func isCoveredByTarget(_ rule: AlertRule, _ event: AlertRuleEvent) -> Bool {
        guard event.subject.monitoredTargetID == nil, let device = event.subject.deviceKey else { return false }
        switch event.kind {
        case .wentOffline, .stillOffline, .cameOnline:
            return targetTimed.contains { $0.rule == rule.id && $0.device == device }
        case .firstSeen, .latency:
            return false
        }
    }

    /// A scan's report about a device a target covers for `rule` while that target's check is
    /// failing for the device.
    private func isHeldByFailingTarget(_ rule: UUID, _ event: AlertRuleEvent) -> Bool {
        guard event.subject.monitoredTargetID == nil, let device = event.subject.deviceKey else { return false }
        return targetTimed.contains { $0.rule == rule && $0.device == device && failingTargets.contains($0.target) }
    }

    private mutating func shouldFire(_ rule: AlertRule, for event: AlertRuleEvent, now: Date) -> Bool {
        if isCoveredByTarget(rule, event) {
            return false
        }
        let stateKey = StateKey(rule, event.subject)
        if let duration = rule.minimumDuration, duration > 0 {
            return durationRuleFires(rule.trigger, duration: duration, event: event, key: stateKey, now: now)
        }
        guard case let .latencyAbove(threshold) = rule.trigger else {
            // A target whose device went down while another device took its address never fails a
            // check: it reports the device still offline, and the scan's report is the target's to
            // make. That report is the outage for a rule without a duration (#576);
            // `isFirstAlertOfOutage` keeps it to one alert per outage, so a rule enabled mid-outage
            // alerts at the next check, as a duration rule does.
            if rule.trigger == .wentOffline, event.kind == .stillOffline, event.subject.monitoredTargetID != nil,
               event.subject.deviceKey != nil {
                return true
            }
            return AlertRuleEngine.triggerMatches(rule.trigger, event.kind)
        }
        guard case let .latency(milliseconds) = event.kind else { return false }
        if milliseconds > threshold {
            return aboveThreshold.insert(stateKey).inserted
        }
        aboveThreshold.remove(stateKey)
        return false
    }

    private mutating func durationRuleFires(
        _ trigger: AlertRuleTrigger, duration: TimeInterval, event: AlertRuleEvent, key: StateKey, now: Date
    ) -> Bool {
        switch (trigger, event.kind) {
        case (.wentOffline, .wentOffline):
            conditionSince[key] = min(event.offlineSince ?? now, now)
            firedEpisodes.remove(key)
        case (.wentOffline, .stillOffline):
            conditionSince[key] = conditionSince[key] ?? now
        case (.wentOffline, .cameOnline):
            endEpisode(key)
            return false
        case (.wentOffline, .latency):
            // Not a recovery: a failed HTTP check (4xx/5xx) still reports a latency.
            return false
        case let (.latencyAbove(threshold), .latency(milliseconds)):
            guard milliseconds > threshold else {
                endEpisode(key)
                return false
            }
            conditionSince[key] = conditionSince[key] ?? now
        case (.latencyAbove, .wentOffline), (.latencyAbove, .stillOffline):
            endEpisode(key)
            return false
        default:
            // Duration means nothing for the other triggers.
            return AlertRuleEngine.triggerMatches(trigger, event.kind)
        }
        guard let since = conditionSince[key], now.timeIntervalSince(since) >= duration else { return false }
        return firedEpisodes.insert(key).inserted
    }

    private mutating func endEpisode(_ key: StateKey) {
        conditionSince[key] = nil
        firedEpisodes.remove(key)
    }
}
