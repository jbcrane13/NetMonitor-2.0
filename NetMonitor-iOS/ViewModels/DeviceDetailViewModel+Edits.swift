import Foundation
import NetMonitorCore
import os
import SwiftData

// MARK: - The user's changes to the shown device (#1020)

extension DeviceDetailViewModel {
    /// Reads `row`, makes `edit` to it and saves, in one step, so no change waits for autosave. After a
    /// failed read, changing or saving a row that is already loaded ends the app instead of throwing (#1013),
    /// so then nothing is changed and the page says so. A change whose save fails stays, and is saved again later.
    func change(_ row: LocalDevice, _ edit: () -> Void) {
        let id = row.id
        do {
            _ = try modelContext?.fetch(FetchDescriptor<LocalDevice>(predicate: #Predicate { $0.id == id }))
        } catch let error as NSError {
            Logger.data.error("Couldn't read a device before changing it (\(error.domain, privacy: .public) \(error.code))")
            self.error = "That couldn't be saved. Try again."
            return
        }
        edit()
        saveContext()
    }

    /// What the user typed in a notes field, on the row the field is for. The interface field reports each key twice.
    func setNotes(_ text: String, on row: LocalDevice) {
        guard text != row.notes ?? "" else { return }
        change(row) { row.notes = text.isEmpty ? nil : text }
    }
}
