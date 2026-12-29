import Foundation
import NetworkScanKit
import OSLog
import SwiftData

/// Remembers, per device, what the model was last shown and what it suggested (#449), so it
/// isn't asked again while the evidence is unchanged and a dismissed suggestion stays gone.
@MainActor
public final class DeviceSuggestionStore {
    public struct Record: Codable, Equatable, Sendable {
        /// ``DeviceEvidence/fingerprint`` of the evidence the model was shown.
        public var fingerprint: String
        /// Nil when the model had nothing worth showing, or once the suggestion was accepted.
        public var suggestion: DeviceSuggestion?
        public var dismissed: Bool

        public init(fingerprint: String, suggestion: DeviceSuggestion?, dismissed: Bool = false) {
            self.fingerprint = fingerprint
            self.suggestion = suggestion
            self.dismissed = dismissed
        }
    }

    static let storageKey = "netmonitor.deviceSuggestions"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func record(for deviceID: UUID) -> Record? {
        load()[deviceID.uuidString]
    }

    public func setRecord(_ record: Record?, for deviceID: UUID) {
        var records = load()
        records[deviceID.uuidString] = record
        save(records)
    }

    public func clearAll() {
        defaults.removeObject(forKey: Self.storageKey)
    }

    private func load() -> [String: Record] {
        guard let data = defaults.data(forKey: Self.storageKey),
              let records = try? JSONDecoder().decode([String: Record].self, from: data)
        else { return [:] }
        return records
    }

    private func save(_ records: [String: Record]) {
        guard let data = try? JSONEncoder().encode(records) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }
}

/// Asks the on-device model what saved devices are and applies its answers as the
/// lowest-ranked identity source (#449, ADR-022). A suggested maker or model is written with
/// source ``IdentitySource/modelSuggestion``, so every other source replaces it. A suggested
/// type is never written until the user accepts it.
@MainActor
public final class DeviceSuggester {
    private let service: any InsightServiceProtocol
    private let store: DeviceSuggestionStore

    public init(service: any InsightServiceProtocol, store: DeviceSuggestionStore) {
        self.service = service
        self.store = store
    }

    /// Asks about each device that needs it and whose evidence changed since the model was
    /// last asked, one at a time. Stops when the task is cancelled. A device of several interfaces
    /// is asked about once, on its primary, where its type and name live (#594).
    /// The pass ends when a device can't be read (#1032).
    public func suggest(for devices: [LocalDevice]) async {
        do { try await ask(about: devices) } catch {
            let error = error as NSError
            Logger(subsystem: "com.netmonitor", category: "DeviceSuggester")
                .error("Suggestions stopped: \(error.domain, privacy: .public) \(error.code, privacy: .public)")
        }
    }

    private func ask(about devices: [LocalDevice]) async throws {
        // Cancelled first: a cancelled task (its device's screen, or the store, gone) must not read
        // the rows, not even to group them.
        guard !Task.isCancelled else { return }
        let primaries = DeviceGroups.project(devices).map(\.primary)
        guard service.isAvailable else {
            // Nothing can answer (the Mac left): a suggestion for older evidence goes rather than
            // staying on show (#642 review).
            try primaries.forEach(dropStaleSuggestion)
            return
        }
        for device in primaries {
            if Task.isCancelled {
                return
            }
            let evidence = DeviceEvidence(device: device)
            guard evidence.needsSuggestion, store.record(for: device.id)?.fingerprint != evidence.fingerprint else { continue }

            try write(device.identity.withoutSuggestions, to: device)
            let asked = store.record(for: device.id)
            let answer = await service.suggestIdentity(evidence)
            if Task.isCancelled {
                return
            }
            switch try outcome(of: answer, for: device, evidence: evidence, asked: asked) {
            case .stop: return
            case .skip: continue
            case .record: break
            }
            let suggestion = answer.map { $0.checked(against: evidence) }
                .flatMap { $0.confidence == .low || $0.isEmpty ? nil : $0 }
            store.setRecord(DeviceSuggestionStore.Record(fingerprint: evidence.fingerprint, suggestion: suggestion), for: device.id)
            if let suggestion {
                try write(device.identity.merging(DeviceIdentity(
                    maker: IdentityValue(suggestion.maker, source: .modelSuggestion),
                    model: IdentityValue(suggestion.model, source: .modelSuggestion)
                )), to: device)
            }
        }
    }

    private enum Outcome {
        /// Use and record the answer.
        case record
        /// Leave this device; go on with the next.
        case skip
        /// End the pass.
        case stop
    }

    /// What to do with `answer` for `device`, asked about `evidence` while its record was `asked`.
    private func outcome(
        of answer: DeviceSuggestion?, for device: LocalDevice, evidence: DeviceEvidence, asked: DeviceSuggestionStore.Record?
    ) throws -> Outcome {
        // The evidence changed while the model answered (a rename, a scan): the answer is about
        // evidence that no longer stands, so it isn't used or recorded, the older suggestion goes,
        // and the next pass asks about the new evidence (#586).
        guard DeviceEvidence(device: device).fingerprint == evidence.fingerprint else {
            if store.record(for: device.id) == asked {
                try dropStaleSuggestion(device)
            }
            return .skip
        }
        // No answer because the service went away (the Mac left, or is busy and backing off) isn't
        // "nothing to suggest": nothing is recorded, so the device is asked again later, and the
        // pass stops rather than asking about every device in turn (#586). A failure while the
        // service stays available (this device's model, a Mac refusal) is recorded as before.
        if answer == nil, !service.isAvailable {
            if store.record(for: device.id) == asked {
                try dropStaleSuggestion(device)
            }
            return .stop
        }
        // The user accepted or dismissed while the model was answering: keep their
        // decision, and a dismissal covers the evidence the model was just shown.
        let decided = store.record(for: device.id)
        if decided != asked {
            if var decided, decided.dismissed {
                decided.fingerprint = evidence.fingerprint
                store.setRecord(decided, for: device.id)
            }
            return .skip
        }
        return .record
    }

    /// The suggested type, shown only while the device's type is unknown and only for the evidence
    /// it was suggested for: a type suggested for older evidence is never shown or accepted.
    public func suggestedType(for device: LocalDevice) -> DeviceType? {
        guard device.deviceType == .unknown, let record = store.record(for: device.id), !record.dismissed,
              let type = record.suggestion?.deviceType, type != .unknown,
              record.fingerprint == DeviceEvidence(device: device).fingerprint
        else { return nil }
        return type
    }

    /// Drops a suggestion made for evidence the device no longer has: its suggested values and its
    /// record, so the device is asked about its new evidence. A dismissal stays.
    private func dropStaleSuggestion(_ device: LocalDevice) throws {
        guard let record = store.record(for: device.id), !record.dismissed,
              record.fingerprint != DeviceEvidence(device: device).fingerprint
        else { return }
        try write(device.identity.withoutSuggestions, to: device)
        store.setRecord(nil, for: device.id)
    }

    /// The pass's only way to change a device: reads the row, writes it and saves, so nothing waits while the
    /// model answers. After a failed read, writing a row not read since ends the app (#1013), and so does saving
    /// a change that was never saved (#1032). A change whose save failed may wait: the caller's save tries again.
    private func write(_ identity: DeviceIdentity, to device: LocalDevice) throws {
        guard identity != device.identity else { return }
        let id = device.id
        _ = try device.modelContext?.fetch(FetchDescriptor<LocalDevice>(predicate: #Predicate { $0.id == id }))
        device.identity = identity
        try? device.modelContext?.save()
    }

    /// Whether a suggestion can be asked for now: the service is available (for the Mac: it offers
    /// identity, the user agreed, it isn't backing off, and the phone isn't scanning).
    public var canSuggest: Bool { service.isAvailable }

    /// Whether the model answered about the device's current evidence (whatever it suggested).
    public func wasAsked(about device: LocalDevice) -> Bool {
        store.record(for: device.id)?.fingerprint == DeviceEvidence(device: device).fingerprint
    }

    /// Who suggested what the device shows: this device's model or the Mac's (#586); nil when it
    /// shows no suggestion.
    public func suggestionSource(for device: LocalDevice) -> InsightSource? {
        guard let record = store.record(for: device.id), !record.dismissed, let suggestion = record.suggestion,
              record.fingerprint == DeviceEvidence(device: device).fingerprint
        else { return nil }
        return suggestion.source ?? .device
    }

    /// Whether the device shows anything the model suggested: its maker, model or type.
    public func isShowingSuggestion(_ device: LocalDevice) -> Bool {
        device.isMakerSuggested || device.isModelSuggested || suggestedType(for: device) != nil
    }

    /// Keeps what the device shows from the suggestion: a shown maker and the model become
    /// user-confirmed, and the suggested type is written while the type is unknown. A
    /// suggested maker that a MAC-prefix maker hides is dropped.
    public func accept(_ device: LocalDevice) {
        var identity = device.identity
        if identity.maker?.source == .modelSuggestion {
            let shown = identity.winningMaker(macPrefixMaker: device.vendor)?.source == .modelSuggestion
            identity.maker = shown ? identity.maker.map { IdentityValue($0.value, source: .userConfirmed) } : nil
        }
        if identity.model?.source == .modelSuggestion {
            identity.model = identity.model.map { IdentityValue($0.value, source: .userConfirmed) }
        }
        if let type = suggestedType(for: device) {
            device.deviceType = type
        }
        if identity != device.identity {
            device.identity = identity
        }
        // Accepting changes the evidence; record it so the model isn't asked about the
        // device it was just told about.
        store.setRecord(DeviceSuggestionStore.Record(fingerprint: DeviceEvidence(device: device).fingerprint, suggestion: nil), for: device.id)
    }

    /// Removes the suggestion; it doesn't come back until the evidence changes.
    public func dismiss(_ device: LocalDevice) {
        removeSuggestedValues(from: device)
        var record = store.record(for: device.id)
            ?? DeviceSuggestionStore.Record(fingerprint: DeviceEvidence(device: device).fingerprint, suggestion: nil)
        record.dismissed = true
        store.setRecord(record, for: device.id)
    }

    private func removeSuggestedValues(from device: LocalDevice) {
        let identity = device.identity.withoutSuggestions
        if identity != device.identity {
            device.identity = identity
        }
    }
}
