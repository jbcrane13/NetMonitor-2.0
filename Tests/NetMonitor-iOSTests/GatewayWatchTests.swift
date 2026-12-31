import Testing
@testable import NetMonitor_iOS
import NetMonitorCore

/// #782: NO GATEWAY after two silent refreshes of a router that had answered, and no guess shown as a figure.
@Suite("GatewayWatch") @MainActor
struct GatewayWatchTests {
    enum Reading: Sendable {
        case reply, silent, none, guessSilent, guessReply, otherSilent, newPath
        var gateway: GatewayInfo? {
            if self == .none { return nil }
            let latency: Double? = self == .reply || self == .guessReply ? 4 : nil
            return GatewayInfo(
                ipAddress: self == .otherSilent ? "192.0.2.9" : "192.0.2.1", latency: latency,
                isAssumed: self == .guessSilent || self == .guessReply
            )
        }
    }

    @Test(arguments: [
        ([Reading.reply, .silent, .silent], true), ([.reply, .none, .guessSilent], true),
        ([.silent, .silent, .silent], false), ([.guessReply, .silent, .silent], false),
        ([.reply, .silent, .reply, .silent], false), ([.reply, .silent, .silent, .reply], false),
        ([.reply, .silent, .silent, .guessReply], false), ([.reply, .otherSilent, .otherSilent], false),
        ([.reply, .newPath, .silent, .silent], false), ([.reply, .silent, .silent, .newPath], false)
    ])
    func silenceAfterAReply(readings: [Reading], isSilent: Bool) {
        var watch = GatewayWatch()
        var changes: UInt64 = 0
        for reading in readings {
            if reading == .newPath { changes += 1 } else { watch.note(reading.gateway, changes: changes) }
        }
        #expect(watch.isSilent(at: changes) == isSilent)
    }

    private func dashboard(_ gateway: any GatewayServiceProtocol, log: ToolActivityLog = ToolActivityLog()) -> DashboardViewModel {
        DashboardViewModel(
            networkMonitor: MockNetworkMonitorService(), wifiService: MockWiFiInfoService(), gatewayService: gateway,
            publicIPService: MockPublicIPService(), deviceDiscoveryService: MockDeviceDiscoveryService(),
            macConnectionService: MockMacConnectionService(), pingService: MockPingService(), activityLog: log,
            networkChanges: JoinGeneration()
        )
    }

    @Test func theBadgeSaysNoGatewayAfterTwoSilentRefreshes() async {
        let gateway = MockGatewayService()
        let vm = dashboard(gateway)
        for (reading, shown) in [(Reading.reply, false), (.silent, false), (.silent, true)] {
            gateway.gateway = reading.gateway
            await vm.refresh()
            #expect((vm.monitoringBadge.word == "NO GATEWAY") == shown)
        }
    }

    @Test func aGuessedReplyTimeIsADashAndStaysOutOfTheHistory() async {
        let guessed = GatewayService(pingService: UITestFakePingService(), gatewayIPProvider: { "192.0.2.1" }, routedIPProvider: { nil })
        let log = ToolActivityLog()
        let vm = dashboard(guessed, log: log)
        await vm.refresh()
        #expect(vm.healthGatewayText == "Gateway —")
        #expect(vm.hidesGuessedFigure)
        #expect(log.entries.first { $0.tool == "Gateway" }?.result == "— (guessed gateway)")
        #expect(guessed.latencyHistory.isEmpty)
    }
}
