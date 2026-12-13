import Foundation
import NetMonitorCore
import SwiftData
import Testing
@testable import NetMonitor_iOS

/// #725: a grouping or interface change whose write fails tells the user, while the device stays
/// open; the message goes once dismissed. Each test makes `DeviceGroupWriter`'s save fail.
extension DeviceGroupingDetailTests {
    private struct SaveFailed: Error {}

    /// A save that works until `fails` is set.
    @MainActor
    private final class SwitchableSave {
        var fails = false

        func run(_ context: ModelContext) throws {
            if fails {
                throw SaveFailed()
            }
            try context.save()
        }
    }

    private static let failingSave: @MainActor (ModelContext) throws -> Void = { _ in throw SaveFailed() }

    /// The studio's two interfaces saved as one device, wired primary.
    private func groupedStudio() throws -> (wired: LocalDevice, wifi: LocalDevice) {
        let wired = try row("192.168.1.60", name: "studio-wired")
        let wifi = try row("192.168.1.13", name: "studio-wifi")
        try DeviceGroupWriter(context: context).group([wired.id, wifi.id], primary: wired.id, source: .user)
        return (wired, wifi)
    }

    @Test("Same device as… that can't be saved says so, and groups nothing")
    func failedGroupingIsShown() throws {
        let wired = try row("192.168.1.60", name: "studio-wired")
        try row("192.168.1.13", name: "studio-wifi")
        let viewModel = detail(wired, groupSave: Self.failingSave)

        try viewModel.groupWith(#require(picker(viewModel).first))
        #expect(viewModel.actionError == "These devices couldn't be grouped. Try again.")
        #expect(viewModel.grouping.toast == nil)
        #expect(try storedDevices().count == 2)
    }

    @Test("Not the same device on a suggestion that can't be saved says so, and the suggestion stays")
    func failedSuggestionDismissalIsShown() throws {
        let wired = try row("192.168.1.60", name: "studio-wired", host: "studio-mac.local")
        try row("192.168.1.13", name: "studio-wifi", host: "studio-mac.local")
        let viewModel = detail(wired, groupSave: Self.failingSave)

        try viewModel.dismissGroupSuggestion(#require(viewModel.grouping.suggestions.first))
        #expect(viewModel.actionError == "That couldn't be saved. Try again.")
        #expect(viewModel.grouping.suggestions.count == 1)
    }

    @Test("Not the same device on an interface that can't be saved says so, and the device keeps both interfaces")
    func failedSeparationIsShown() throws {
        let studio = try groupedStudio()
        let viewModel = detail(studio.wired, groupSave: Self.failingSave)

        try viewModel.separateInterface(#require(viewModel.projection?.members.first { $0.id == studio.wifi.id }))
        #expect(viewModel.actionError == "The interface couldn't be separated. Try again.")
        #expect(viewModel.projection?.members.count == 2)
        #expect(try storedDevices().count == 1)
    }

    @Test("Undo that can't be saved says so, and the toast still offers Undo")
    func failedUndoIsShown() throws {
        let wired = try row("192.168.1.60", name: "studio-wired")
        try row("192.168.1.13", name: "studio-wifi")
        let save = SwitchableSave()
        let viewModel = detail(wired, groupSave: save.run)
        try viewModel.groupWith(#require(picker(viewModel).first))
        #expect(viewModel.actionError == nil)

        save.fails = true
        viewModel.undoGrouping()
        #expect(viewModel.actionError == "That couldn't be undone. Try again.")
        #expect(viewModel.grouping.toast?.undo != nil)
        #expect(try storedDevices().count == 1)
    }

    @Test("Remove this interface that can't be saved says so, and the interface stays")
    func failedRemovalIsShown() throws {
        let studio = try groupedStudio()
        let viewModel = detail(studio.wired, groupSave: Self.failingSave)

        try viewModel.removeInterface(#require(viewModel.projection?.members.first { $0.id == studio.wifi.id }))
        #expect(viewModel.actionError == "The interface couldn't be removed. Try again.")
        #expect(viewModel.projection?.members.count == 2)
        #expect(try ModelContext(container).fetch(FetchDescriptor<LocalDevice>()).count == 2)
    }

    @Test("A dismissed failure is gone, and doesn't come back when the device is opened again")
    func dismissedFailureDoesNotComeBack() throws {
        let studio = try groupedStudio()
        let viewModel = detail(studio.wired, groupSave: Self.failingSave)
        try viewModel.removeInterface(#require(viewModel.projection?.members.first { $0.id == studio.wifi.id }))
        #expect(viewModel.actionError != nil)

        viewModel.dismissActionError()
        #expect(viewModel.actionError == nil)
        #expect(viewModel.error == nil)
        viewModel.loadDevice(id: studio.wired.id, context: context)
        #expect(viewModel.actionError == nil)
    }

    @Test("Why a device couldn't open belongs to the not-found screen, and goes when a device opens")
    func aFailedOpenIsNotAnActionError() throws {
        let wired = try row("192.168.1.60", name: "studio-wired")
        let viewModel = detail(wired)

        viewModel.loadDevice(ipAddress: "192.168.1.99", networkID: home, context: context)
        #expect(viewModel.device == nil)
        #expect(viewModel.error == DeviceDetailViewModel.notInLatestScanMessage)
        #expect(viewModel.actionError == nil)

        viewModel.loadDevice(id: wired.id, context: context)
        #expect(viewModel.device?.id == wired.id)
        #expect(viewModel.error == nil)
        #expect(viewModel.actionError == nil)
    }
}
