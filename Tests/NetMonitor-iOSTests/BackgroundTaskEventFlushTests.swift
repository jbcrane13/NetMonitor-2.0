import Foundation
import NetMonitorCore
import Testing
@testable import NetMonitor_iOS

/// #517: a background task saves the events it logged before it completes. iOS can suspend the
/// app as soon as the task completes, before the event store's 1 s write debounce fires.
@MainActor
struct BackgroundTaskEventFlushTests {
    @Test func aTaskSavesItsEventsBeforeItCompletes() throws {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("BackgroundTaskEventFlushTests-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        // The app's store: file-backed, with the app's 1 s write debounce.
        let events = NetworkEventService(fileURL: fileURL)
        let service = BackgroundTaskService(registerTask: { _, _, _ in false }, flushEvents: { events.flush() })
        events.log(type: .scanComplete, title: "Scan Complete — 3 devices found", details: nil, severity: .info)

        var savedWhenCompleted: [String]?
        var completedWith: Bool?
        service.finish(success: true) { success in
            completedWith = success
            // What a relaunch after iOS ends the suspended app would load.
            savedWhenCompleted = NetworkEventService(fileURL: fileURL).events.map(\.title)
        }

        #expect(completedWith == true)
        #expect(savedWhenCompleted == ["Scan Complete — 3 devices found"])
    }
}
