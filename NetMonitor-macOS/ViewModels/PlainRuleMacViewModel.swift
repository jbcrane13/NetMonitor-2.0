import Foundation
import NetMonitorCore
import os
import SwiftData

/// The Rules tab's "Describe a rule…" field (#450). The composer reads the text and drafts a
/// rule; nothing is saved until `confirm`.
@MainActor
@Observable
final class PlainRuleMacViewModel {
    var text = ""
    /// The alert draft under review, as the user edits it.
    var draft: AlertRuleDraft?
    /// Also add a monitoring target for the draft's device.
    var addsTarget = false
    /// Start monitoring (every enabled target) on Confirm, offered while it is stopped.
    var startsMonitoring = true
    /// Confirm couldn't save the monitoring target: nothing was saved, and the draft stays for another try.
    private(set) var saveFailed = false
    /// Set by the port-scan draft's button: the Port Scanner to open, prefilled.
    var openPortScan: PortScanRequest?
    let composer: PlainRuleComposer
    let timing: RuleTiming
    /// The targets as submitted. Monitoring skips a turned-off one, so the draft offers to turn
    /// it back on.
    private var targets: [NetworkTarget] = []
    /// The device each linked target checks, by target ID.
    private var targetLinks: [UUID: UUID] = [:]

    init(parser: any RuleIntentParsing = UITestPlainRules.parser, timing: RuleTiming = RuleTiming(targetCheckInterval: TargetDefaults.interval())) {
        composer = PlainRuleComposer(parser: parser, platform: .mac)
        self.timing = timing
    }

    var isAvailable: Bool { composer.isAvailable }

    /// The notes for the draft as edited.
    var notes: [String] {
        guard let draft else { return [] }
        var timing = timing
        if let interval = draft.device.flatMap(checkInterval) {
            timing.targetCheckInterval = interval
        }
        return draft.notes(addingTarget: addsTarget, timing: timing)
    }

    /// The draft's device has a turned-off target, which `confirm` turns back on instead of adding another.
    var reusesDisabledTarget: Bool {
        draft?.device.flatMap(disabledTarget) != nil
    }

    /// Whether `target` checks `device`: a linked target checks the device it is linked to,
    /// whatever its address; an unlinked one checks whichever device has its address. Any of a
    /// device's interfaces counts (#594).
    private func checks(_ target: NetworkTarget, _ device: RuleDevice) -> Bool {
        Self.checks(
            target, deviceID: device.id, address: device.ipAddress, linkedDevice: targetLinks[target.id],
            memberIDs: device.memberIDs, addresses: device.addresses
        )
    }

    static func checks(
        _ target: NetworkTarget, deviceID: UUID, address: String?, linkedDevice: UUID?,
        memberIDs: Set<UUID> = [], addresses: Set<String> = []
    ) -> Bool {
        if let linkedDevice {
            return linkedDevice == deviceID || memberIDs.contains(linkedDevice)
        }
        return target.host == address || addresses.contains(target.host)
    }

    /// Whether an enabled target checks the device, by the same rule as the draft: the rule
    /// editor's warning uses it too.
    static func isMonitored(
        deviceID: UUID, address: String?, targets: [NetworkTarget], linkedDevice: (UUID) -> UUID?,
        memberIDs: Set<UUID> = [], addresses: Set<String> = []
    ) -> Bool {
        targets.contains {
            $0.isEnabled && checks(
                $0, deviceID: deviceID, address: address, linkedDevice: linkedDevice($0.id), memberIDs: memberIDs, addresses: addresses
            )
        }
    }

    /// How often the device is checked: by its enabled targets, else by a turned-off one that
    /// `confirm` would turn back on. By device, not address (#576): a target linked to another
    /// device at this address doesn't check it.
    private func checkInterval(for device: RuleDevice) -> TimeInterval? {
        let checking = targets.filter { checks($0, device) }
        return checking.filter(\.isEnabled).map(\.checkInterval).min() ?? checking.first?.checkInterval
    }

    private func disabledTarget(for device: RuleDevice) -> NetworkTarget? {
        targets.first { !$0.isEnabled && checks($0, device) }
    }

    /// `submit(candidates:)` for saved rows (complete groups): one candidate per device (#594).
    func submit(
        devices: [LocalDevice], targets: [NetworkTarget], isScanning: Bool, linkedDevice: (UUID) -> UUID? = { _ in nil }
    ) async {
        let candidates = DeviceGroups.project(devices).map(RuleDevice.init)
        await submit(candidates: candidates, targets: targets, isScanning: isScanning, linkedDevice: linkedDevice)
    }

    /// - Parameters:
    ///   - candidates: the devices the rule can name (`RuleDevice.candidates(network:in:)`).
    ///   - linkedDevice: the device a rule linked a target to (`AlertRuleStore.device(forTarget:)`).
    func submit(
        candidates: [RuleDevice], targets: [NetworkTarget], isScanning: Bool, linkedDevice: (UUID) -> UUID? = { _ in nil }
    ) async {
        draft = nil
        self.targets = targets
        targetLinks = Dictionary(uniqueKeysWithValues: targets.compactMap { target in linkedDevice(target.id).map { (target.id, $0) } })
        // Monitoring checks enabled targets only; a turned-off one doesn't make the device monitored.
        let enabled = targets.filter(\.isEnabled)
        // The addresses of devices an enabled target checks: a linked target counts only for its
        // own device, an unlinked one for the device at its address.
        let monitored = candidates.filter { device in enabled.contains { checks($0, device) } }
        await composer.submit(
            text,
            devices: candidates,
            timing: timing,
            targetHosts: Set(monitored.map(\.ipAddress)),
            isScanning: isScanning
        )
        adoptOutcome()
    }

    func choose(_ device: RuleDevice) {
        composer.choose(device)
        adoptOutcome()
    }

    /// Whether the draft relies on a monitoring target: it adds one, or its device has one.
    var usesTarget: Bool {
        guard let draft else { return false }
        return (addsTarget && draft.offersTarget) || draft.hasTarget
    }

    /// Saves the monitoring target when asked, then the reviewed draft, and clears the field. Without its target the rule
    /// may never fire, so a target that can't be saved stops here (#1230).
    /// With `startMonitoring`, monitoring starts after everything is saved, so it checks the new
    /// target with the others.
    func confirm(store: AlertRuleStore, context: ModelContext, session: MonitoringSession?, startMonitoring: Bool = false) {
        guard let draft else { return }
        var rule = draft.rule
        rule.name = rule.name.trimmingCharacters(in: .whitespaces)
        guard !rule.name.isEmpty else { return }
        // As saved now: since the draft was made, a target may have been added, or an interface separated from the device.
        let saved = try? context.fetch(FetchDescriptor<NetworkTarget>())
        targets = saved ?? targets
        targetLinks = Dictionary(uniqueKeysWithValues: targets.compactMap { target in store.device(forTarget: target.id).map { (target.id, $0) } })
        var device = draft.device
        if let id = device?.id, let row = try? context.fetch(FetchDescriptor<LocalDevice>(predicate: #Predicate { $0.id == id })).first {
            device = RuleDevice(MacRuleAlerts.device(of: row))
            device?.id = id // The row the rule names, also when it isn't the primary any more.
        }
        let checking = device.map { device in targets.filter { $0.isEnabled && checks($0, device) } } ?? []
        let isLinked = checking.contains { targetLinks[$0.id] != nil }
        if saved != nil, usesTarget, !isLinked, let device, let link = linkToAdd(checking, for: device, in: context) {
            store.link(target: link.target, to: link.row)
        } else if addsTarget, draft.offersTarget, !isLinked, let device {
            // A change to a row that can't be read deletes it once the store works again.
            guard saved != nil else {
                saveFailed = true
                return
            }
            let targetID: UUID
            do {
                if let existing = disabledTarget(for: device), existing.modelContext != nil {
                    targetID = existing.id
                    existing.isEnabled = true
                    do {
                        try context.save()
                    } catch {
                        existing.isEnabled = false
                        throw error
                    }
                    session?.monitorAddedTarget(existing)
                } else {
                    let target = NetworkTarget(
                        name: device.displayName,
                        host: device.ipAddress,
                        targetProtocol: .icmp,
                        checkInterval: timing.targetCheckInterval,
                        timeout: TargetDefaults.timeout()
                    )
                    targetID = target.id
                    try TargetAdder.add(target, to: context, session: session)
                }
            } catch {
                Logger.data.error("Failed to save the rule's monitoring target: \(error, privacy: .public)")
                saveFailed = true
                return
            }
            // The target checks this device even if its address changes (#450 review).
            store.link(target: targetID, to: device.id)
        }
        store.add(rule)
        if startMonitoring, let session, !session.isMonitoring {
            session.startMonitoring()
        }
        cancel()
    }

    /// The target that follows the device from now on, and the interface at its address: separated later, that one keeps it.
    /// A ping first. Not "Gateway" (#1141), and not one at an address where another device was seen last, or that a device
    /// of another network has.
    private func linkToAdd(_ checking: [NetworkTarget], for device: RuleDevice, in context: ModelContext) -> (target: UUID, row: UUID)? {
        let own = checking.filter { $0.name != "Gateway" }.sorted { $0.name < $1.name }
        let pingFirst = own.filter { $0.targetProtocol == .icmp } + own.filter { $0.targetProtocol != .icmp }
        return pingFirst.compactMap { target -> (target: UUID, row: UUID)? in
            let host = target.host
            let rows = (try? context.fetch(FetchDescriptor<LocalDevice>(predicate: #Predicate { $0.ipAddress == host }))) ?? []
            // Another device seen at the same moment makes it unclear, whichever row comes first.
            guard let last = rows.max(by: { $0.lastSeen < $1.lastSeen }),
                  rows.allSatisfy({ device.memberIDs.contains($0.id) ? true : $0.lastSeen < last.lastSeen }) else { return nil }
            return rows.allSatisfy { $0.networkProfileID == last.networkProfileID } ? (target.id, last.id) : nil
        }.first
    }

    func cancel() {
        saveFailed = false
        text = ""
        draft = nil
        addsTarget = false
        startsMonitoring = true
        targets = []
        targetLinks = [:]
        composer.clear()
    }

    private func adoptOutcome() {
        saveFailed = false
        if case var .alert(alert) = composer.outcome {
            // The composer matched targets by address; a linked target counts only for its own device.
            if let device = alert.device {
                alert.hasTarget = targets.contains { $0.isEnabled && checks($0, device) }
            }
            draft = alert
            addsTarget = alert.offersTarget
        } else {
            draft = nil
            addsTarget = false
        }
    }
}
