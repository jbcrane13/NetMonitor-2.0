import Testing
@testable import NetMonitor_iOS
import NetMonitorCore

/// #782: NO GATEWAY after two silent refreshes of a router that had answered, and no guess shown as a figure.
@Suite("GatewayWatch") @MainActor
struct GatewayWatchTests {
    enum Reading: Sendable {
        case reply, silent, none, guessSilent, guessReply, otherSilent, newPath
        var gateway: GatewayInfo? {
            let latency: Double? = self == .reply || self == .guessReply ? 4 : nil
            return self == .none ? nil : GatewayInfo(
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

    private func dashboard(_ gateway: any GatewayServiceProtocol) -> DashboardViewModel {
        DashboardViewModel(
            networkMonitor: MockNetworkMonitorService(), wifiService: MockWiFiInfoService(), gatewayService: gateway,
            publicIPService: MockPublicIPService(), deviceDiscoveryService: MockDeviceDiscoveryService(),
            macConnectionService: MockMacConnectionService(), pingService: MockPingService(), activityLog: ToolActivityLog(),
            networkChanges: JoinGeneration()
        )
    }

    @Test func theBadgeSaysNoGatewayAfterTwoSilentRefreshes() async {
        let gateway = MockGatewayService()
        let vm = dashboard(gateway)
        // The second refresh is cancelled, as on leaving the Dashboard mid-probe: it is no miss.
        for (reading, cancelled, shown) in [(Reading.reply, false, false), (.silent, true, false), (.silent, false, false), (.silent, false, true)] {
            gateway.gateway = reading.gateway
            let refresh = Task { await vm.refresh() }
            if cancelled { refresh.cancel() }
            await refresh.value
            #expect((vm.monitoringBadge.word == "NO GATEWAY") == shown)
        }
    }

    @Test func aGuessedReplyStaysOutOfTheHistory() async {
        let guessed = GatewayService(pingService: UITestFakePingService(), gatewayIPProvider: { "192.0.2.1" }, routedIPProvider: { nil })
        await guessed.detectGateway()
        #expect(guessed.gateway?.latency != nil)
        #expect(guessed.latencyHistory.isEmpty)
    }
}
