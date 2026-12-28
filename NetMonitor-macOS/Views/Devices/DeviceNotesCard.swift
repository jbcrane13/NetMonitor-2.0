import SwiftUI
import SwiftData
import NetMonitorCore
import os

/// Device detail's Notes (#594): the row's notes, editable as before, then every other
/// interface's notes, each labelled by its address and editable on that row. New notes go to the
/// row the detail shows (the primary). Used by both device detail views.
struct DeviceNotesCard: View {
    let device: DeviceProjection
    /// The row whose notes are the editable field (the detail's device, the primary).
    let row: LocalDevice
    let isEditing: Bool
    @Binding var editedNotes: String
    /// Drafts of the other members' notes, by row ID.
    @Binding var editedMemberNotes: [UUID: String]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Notes", systemImage: "note.text")
                .font(.headline)

            Divider()

            if device.isGroup {
                interfaceLabel(row)
            }
            if isEditing {
                TextEditor(text: $editedNotes)
                    .frame(minHeight: 80)
                    .scrollContentBackground(.hidden)
                    .background(MacTheme.Colors.chartSurfaceShallow)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .accessibilityIdentifier("deviceDetail_textfield_notes")
            } else {
                if let notes = row.notes, !notes.isEmpty {
                    Text(notes)
                        .font(.body)
                        .foregroundStyle(MacTheme.Colors.textSecondary)
                        .accessibilityIdentifier("deviceDetail_label_notes")
                } else {
                    Text("No notes")
                        .font(.body)
                        .foregroundStyle(MacTheme.Colors.labelTertiary)
                        .italic()
                }
            }
            ForEach(membersWithNotes, id: \.id) { member in
                memberNotes(member)
            }
        }
        .macGlassCard(cornerRadius: MacTheme.Layout.cardCornerRadius)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("deviceDetail_card_notes")
    }

    /// The other members whose notes are shown: those with notes, and while editing, those with a
    /// draft.
    private var membersWithNotes: [LocalDevice] {
        device.members.filter { member in
            member.id != row.id && (!(member.notes ?? "").isEmpty || (isEditing && editedMemberNotes[member.id] != nil))
        }
    }

    private func interfaceLabel(_ member: LocalDevice) -> some View {
        Text(member.ipAddress)
            .font(.caption)
            .fontDesign(.monospaced)
            .foregroundStyle(MacTheme.Colors.labelTertiary)
    }

    private func memberNotes(_ member: LocalDevice) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            interfaceLabel(member)
            if isEditing {
                TextEditor(text: Binding(
                    get: { editedMemberNotes[member.id] ?? "" },
                    set: { editedMemberNotes[member.id] = $0 }
                ))
                .frame(minHeight: 60)
                .scrollContentBackground(.hidden)
                .background(MacTheme.Colors.chartSurfaceShallow)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .accessibilityIdentifier("deviceDetail_textfield_notes_\(member.ipAddress)")
            } else {
                Text(member.notes ?? "")
                    .font(.body)
                    .foregroundStyle(MacTheme.Colors.textSecondary)
                    .accessibilityIdentifier("deviceDetail_label_notes_\(member.ipAddress)")
            }
        }
        .padding(.top, 4)
    }

    /// The drafts `startEditing` begins with: every other member's notes.
    static func memberDrafts(_ device: DeviceProjection, row: LocalDevice) -> [UUID: String] {
        Dictionary(uniqueKeysWithValues: device.members.compactMap { member in
            guard member.id != row.id, let notes = member.notes, !notes.isEmpty else { return nil }
            return (member.id, notes)
        })
    }

    /// Writes the drafts to their rows.
    static func save(_ drafts: [UUID: String], to device: DeviceProjection) {
        for member in device.members {
            if let draft = drafts[member.id] {
                member.notes = draft.isEmpty ? nil : draft
            }
        }
    }
}

/// A device detail's edits (#594): the name, notes and type on the row the detail shows (the
/// primary), and the other interfaces' notes on their own rows.
struct DeviceDetailEdits {
    var name: String
    var notes: String
    var type: DeviceType
    var memberNotes: [UUID: String]

    /// Applies the edits and saves once with `save`; on failure `context` is rolled back (the edits
    /// are undone) and the error rethrown for the detail to show.
    @MainActor
    func commit(
        to row: LocalDevice, device: DeviceProjection, in context: ModelContext,
        save: (ModelContext) throws -> Void = { try $0.save() }
    ) throws {
        try context.commitOrRollback(save: save) {
            try context.readRows([row.id] + Array(memberNotes.keys))
            row.customName = name.isEmpty ? nil : name
            row.notes = notes.isEmpty ? nil : notes
            row.deviceType = type
            DeviceNotesCard.save(memberNotes, to: device)
        }
    }
}

extension ModelContext {
    /// Reads these device rows. Writing to a loaded row after a failed read ends the app unless the
    /// row has been read since (#1013), so read before writing.
    func readRows(_ ids: [UUID]) throws {
        _ = try fetch(FetchDescriptor<LocalDevice>(predicate: #Predicate { ids.contains($0.id) }))
    }

    /// False when the row can't be read; then it mustn't be written to.
    func canChange(_ device: LocalDevice) -> Bool {
        do {
            try readRows([device.id])
            return true
        } catch {
            let error = error as NSError
            Logger.discovery.error("Device left unchanged, unreadable: \(error.domain, privacy: .public) \(error.code, privacy: .public)")
            return false
        }
    }
}

extension View {
    /// The alert a device detail shows when its edits couldn't be saved.
    func saveErrorAlert(_ message: Binding<String?>) -> some View {
        alert("Couldn't Save the Changes", isPresented: Binding(get: { message.wrappedValue != nil }, set: {
            if !$0 {
                message.wrappedValue = nil
            }
        })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(message.wrappedValue ?? "")
        }
    }
}
