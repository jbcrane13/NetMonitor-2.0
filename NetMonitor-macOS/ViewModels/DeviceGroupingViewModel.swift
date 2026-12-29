import Foundation
import NetMonitorCore
import os
import SwiftData

/// The user's device-group actions on device detail (#594 PR2): accept or dismiss a suggestion,
/// "Same device as…", "Not the same device", and a session Undo (the toast's and Edit › Undo).
///
/// One model for the window, held above device detail: grouping changes the device's ID (a row's
/// becomes its group's), which recreates the detail view, so the toast and the undo receipt live
/// here. Choices and wording are Core's `DeviceGroupingChoices`, shared with the iPhone. Every
/// write goes through `DeviceGroupWriter`, which works in its own context; lists refresh on its
/// save. Views read state; the model fetches when detail shows a device, the picker opens, the
/// search changes, or an action changes the rows.
@MainActor @Observable final class DeviceGroupingViewModel {
    struct Toast: Equatable {
        let message: String
        let canUndo: Bool
    }

    /// The action Edit › Undo reverses, which names it there.
    enum Action {
        case group
        case separate

        var undoName: String {
            switch self {
            case .group: "Group Devices"
            case .separate: "Separate Device"
            }
        }
    }

    /// The device a detail view shows (its primary row), where its rows are, and that view's token.
    private struct Shown {
        let primary: UUID
        let container: ModelContainer
        let viewer: UUID?
        /// Saves that view's draft (#619); Undo has no other way to it, from the toast or Edit › Undo (#1033).
        let commitEdits: () -> Void
    }

    /// A "Same device as…" the user said was a different device before: waiting for "Group them
    /// anyway?".
    struct PendingOverride: Equatable {
        let rowIDs: [UUID]
        let anchor: UUID
        let otherName: String
    }

    private(set) var toast: Toast?
    private(set) var pendingOverride: PendingOverride?
    private(set) var errorMessage: String?
    /// A row of the device the list should select after the last action or undo (any member's ID
    /// selects its device), with a counter so the same row selects again.
    private(set) var selection: (rowID: UUID, revision: Int)?
    /// "Same Bonjour name as X: same device?" for the device detail shows.
    private(set) var suggestions: [DeviceProjection] = []
    /// The picker's devices, for `search`.
    private(set) var candidates: [DeviceProjection] = []
    /// The picker's search; set through ``search(_:)``.
    private(set) var search = ""

    /// The device detail shows; nil once it closes.
    private var shown: Shown?
    /// The network's rows read when the picker opened; the search filters them.
    private var pickerRows: [LocalDevice] = []
    private var last: (undo: DeviceGroupUndo, container: ModelContainer, anchor: UUID)?
    private weak var undoManager: UndoManager?
    private var toastTask: Task<Void, Never>?
    private let toastDuration: Duration
    private let now: () -> Date
    /// Where a grouping action reports a device coming back online (an offline device grouped
    /// into an online one, #619): the app's dispatcher; nil reports nothing.
    private let dispatcher: (any DeviceEventDispatcherProtocol)?

    /// Re-reads the shown device's suggestions after a save in its container: a scan can record
    /// the Bonjour host on the *other* device, which changes nothing the detail view keys on.
    /// Set once in `init` and read once in `deinit`, which runs on no actor before Swift 6.2.
    nonisolated(unsafe) private var saveObserver: (any NSObjectProtocol)?

    init(
        toastDuration: Duration = .seconds(10), now: @escaping () -> Date = Date.init, dispatcher: (any DeviceEventDispatcherProtocol)? = nil
    ) {
        self.toastDuration = toastDuration
        self.now = now
        self.dispatcher = dispatcher
        saveObserver = NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: nil, queue: .main) { [weak self] note in
            // The notification's object is the context that saved.
            let container = (note.object as? ModelContext)?.container
            MainActor.assumeIsolated { self?.saved(in: container) }
        }
    }

    deinit {
        if let saveObserver {
            NotificationCenter.default.removeObserver(saveObserver)
        }
    }

    // MARK: - Reading

    /// The detail view `viewer` shows `device`: reads its suggestions.
    func show(_ device: DeviceProjection, in context: ModelContext, viewer: UUID, commitEdits: @escaping () -> Void = {}) {
        shown = Shown(primary: device.primary.id, container: context.container, viewer: viewer, commitEdits: commitEdits)
        refreshSuggestions()
    }

    /// The detail view `viewer` closed: forgets its device, unless another view shows one since
    /// (grouping recreates the detail view, and the old one can close after the new one opened).
    func hide(viewer: UUID) {
        guard shown?.viewer == viewer else { return }
        shown = nil
        suggestions = []
    }

    /// "Same device as…" opened for `device`: reads its network's rows once.
    func openPicker(for device: DeviceProjection, in context: ModelContext) {
        shown = Shown(
            primary: device.primary.id, container: context.container, viewer: shown?.viewer, commitEdits: shown?.commitEdits ?? {}
        )
        pickerRows = Self.networkRows(of: device, in: context)
        search = ""
        refreshCandidates()
    }

    func search(_ text: String) {
        search = text
        refreshCandidates()
    }

    func closePicker() {
        pickerRows = []
        candidates = []
        search = ""
    }

    /// The network's rows of `device`, complete groups (a group lives on one network).
    static func networkRows(of device: DeviceProjection, in context: ModelContext) -> [LocalDevice] {
        let network = device.primary.networkProfileID
        let descriptor = network.map { id in FetchDescriptor<LocalDevice>(predicate: #Predicate { $0.networkProfileID == id }) }
            ?? FetchDescriptor<LocalDevice>(predicate: #Predicate { $0.networkProfileID == nil })
        return ((try? context.fetch(descriptor)) ?? []).filter { $0.modelContext != nil && !$0.isDeleted }
    }

    /// The device `rowID` belongs to now, read in a fresh context on `container`.
    private static func device(of rowID: UUID, in context: ModelContext) -> DeviceProjection? {
        guard let row = try? context.fetch(FetchDescriptor<LocalDevice>(predicate: #Predicate { $0.id == rowID })).first else { return nil }
        return try? DeviceGroups.device(of: row, in: context)
    }

    private func saved(in container: ModelContainer?) {
        guard let container, container === shown?.container else { return }
        refreshSuggestions()
    }

    private func refreshSuggestions() {
        guard let shown else { return }
        let context = ModelContext(shown.container)
        guard let device = Self.device(of: shown.primary, in: context) else {
            suggestions = []
            return
        }
        suggestions = DeviceGroups.suggestions(for: device, among: Self.networkRows(of: device, in: context), now: now())
    }

    private func refreshCandidates() {
        guard let shown, !pickerRows.isEmpty, let device = DeviceGroups.project(pickerRows).first(where: { $0.contains(shown.primary) })
        else {
            candidates = []
            return
        }
        candidates = DeviceGroupingChoices.candidates(for: device, among: pickerRows, now: now(), search: search)
    }

    // MARK: - Actions

    /// "Same device" on a suggestion, or a pick in "Same device as…": `other` joins `device`, which
    /// keeps its group and primary (the anchor). An exclusion between them asks first
    /// (`pendingOverride`).
    /// `commitEdits` saves a draft the detail is editing first (#619): grouping can change the
    /// device's identity, which recreates the detail and would drop it.
    func group(
        _ device: DeviceProjection, with other: DeviceProjection, in context: ModelContext, undoManager: UndoManager?,
        commitEdits: () -> Void = {}
    ) {
        commitEdits()
        self.undoManager = undoManager
        let rowIDs = DeviceGroupingChoices.rowIDs(joining: other, to: device)
        do {
            let undo = try DeviceGroupWriter(context: context, dispatcher: dispatcher).groupForUser(rowIDs, primary: device.primary.id)
            let message = DeviceGroupingChoices.grouped(with: other.displayName)
            completed(undo, .group, container: context.container, anchor: device.primary.id, message: message)
        } catch DeviceGroupWriter.Refusal.excluded {
            pendingOverride = PendingOverride(rowIDs: rowIDs, anchor: device.primary.id, otherName: other.displayName)
        } catch {
            fail("group", title: "Couldn't group the devices", error)
        }
    }

    /// "Group them anyway": the exclusions between the two devices are cleared and they group.
    func confirmOverride(in context: ModelContext, commitEdits: () -> Void = {}) {
        guard let pending = pendingOverride else { return }
        commitEdits()
        pendingOverride = nil
        do {
            let undo = try DeviceGroupWriter(context: context, dispatcher: dispatcher)
                .groupForUser(pending.rowIDs, primary: pending.anchor, overridingExclusions: true)
            let message = DeviceGroupingChoices.grouped(with: pending.otherName)
            completed(undo, .group, container: context.container, anchor: pending.anchor, message: message)
        } catch {
            fail("group anyway", title: "Couldn't group the devices", error)
        }
    }

    func cancelOverride() {
        pendingOverride = nil
    }

    /// "Not the same device" on a suggestion: the suggestion goes and doesn't come back.
    func dismissSuggestion(_ other: DeviceProjection, for device: DeviceProjection, in context: ModelContext) {
        do {
            try DeviceGroupWriter(context: context).exclude(device.primary.id, other.primary.id)
        } catch {
            fail("dismiss suggestion", title: "Couldn't dismiss the suggestion", error)
        }
        refreshSuggestions()
    }

    /// "Not the same device" on an interface of a group: it becomes a device of its own, excluded
    /// from the rest so no scan regroups it. The list keeps showing the device it left.
    func separate(
        _ member: LocalDevice, from device: DeviceProjection, in context: ModelContext, undoManager: UndoManager?,
        commitEdits: () -> Void = {}
    ) {
        commitEdits()
        self.undoManager = undoManager
        let address = member.ipAddress
        let remaining = device.members.first { $0.id != member.id }?.id ?? member.id
        do {
            let undo = try DeviceGroupWriter(context: context, dispatcher: dispatcher).ungroupForUser(member.id)
            completed(undo, .separate, container: context.container, anchor: remaining, message: DeviceGroupingChoices.separated(address))
        } catch {
            fail("separate", title: "Couldn't separate \(address)", error)
        }
    }

    /// The toast's Undo and Edit › Undo: reverses the last action, when its devices haven't
    /// changed since. Saves the shown detail's draft first, as grouping does (#1033).
    func undo() {
        guard let last else { return }
        shown?.commitEdits()
        self.last = nil
        undoManager?.removeAllActions(withTarget: self)
        do {
            try DeviceGroupWriter(container: last.container, dispatcher: dispatcher).undo(last.undo)
            select(last.anchor)
            hideToast()
        } catch {
            show(Toast(message: DeviceGroupingChoices.undoUnavailable, canUndo: false))
            if !(error is DeviceGroupWriter.Refusal) {
                Logger.data.error("Undoing a device-group action failed: \(String(describing: type(of: error)), privacy: .public)")
            }
        }
        refreshSuggestions()
    }

    func hideToast() {
        toastTask?.cancel()
        toastTask = nil
        toast = nil
    }

    func clearError() {
        errorMessage = nil
    }

    // MARK: - Helpers

    private func completed(_ undo: DeviceGroupUndo, _ action: Action, container: ModelContainer, anchor: UUID, message: String) {
        select(anchor)
        // The shown device's ID may have changed (a row became a group): follow its anchor row.
        shown = Shown(primary: anchor, container: container, viewer: shown?.viewer, commitEdits: shown?.commitEdits ?? {})
        refreshSuggestions()
        guard !undo.isEmpty else { return }
        last = (undo, container, anchor)
        if let undoManager {
            undoManager.removeAllActions(withTarget: self)
            undoManager.registerUndo(withTarget: self) { model in
                MainActor.assumeIsolated { model.undo() }
            }
            // Edit › Undo's action name ("Undo Group Devices") where the menu shows names.
            undoManager.setActionName(action.undoName)
        }
        show(Toast(message: message, canUndo: true))
    }

    private func select(_ rowID: UUID) {
        selection = (rowID, (selection?.revision ?? 0) + 1)
    }

    private func show(_ toast: Toast) {
        toastTask?.cancel()
        self.toast = toast
        let duration = toastDuration
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }

    /// Logs the operation and the error, never an address or a name; a writer's refusal (the
    /// devices changed under the action) shows the fixed wording.
    private func fail(_ operation: String, title: String, _ error: any Error) {
        Logger.data.error("Device-group action \(operation, privacy: .public) failed: \(String(describing: type(of: error)), privacy: .public)")
        // A refusal means the rows changed under the action; its own description says nothing useful.
        errorMessage = error is DeviceGroupWriter.Refusal ? "\(title). These devices changed since." : "\(title): \(error.localizedDescription)"
    }
}
