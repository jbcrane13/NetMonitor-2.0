import Testing
import Foundation
@testable import NetMonitor_iOS
import NetMonitorCore

/// #722: the Home badge says what the app is doing, not only that a network path exists.
@Suite("MonitoringBadgeState")
struct MonitoringBadgeStateTests {
    private func resolve(
        isConnected: Bool = true,
        connectionType: ConnectionType = .wifi,
        isScanning: Bool = false,
        autoRefreshInterval: Int = 60
    ) -> MonitoringBadgeState {
        .resolve(
            isConnected: isConnected,
            connectionType: connectionType,
            isScanning: isScanning,
            autoRefreshInterval: autoRefreshInterval
        )
    }

    // MARK: - One state each

    @Test func refreshingAutomaticallyOnWiFiIsLive() {
        #expect(resolve() == .live)
    }

    @Test func wiredNetworkIsLiveToo() {
        #expect(resolve(connectionType: .ethernet) == .live)
    }

    @Test func aPathOfNoKnownTypeIsNotCalledCellular() {
        // A satisfied path that is neither Wi-Fi, wired nor cellular (a VPN's, say).
        #expect(resolve(connectionType: .none) == .live)
    }

    @Test func manualAutoRefreshIsManual() {
        #expect(resolve(autoRefreshInterval: 0) == .manual)
    }

    @Test func aRunningScanIsScanning() {
        #expect(resolve(isScanning: true) == .scanning)
    }

    @Test func cellularOnlyIsCellular() {
        #expect(resolve(connectionType: .cellular) == .cellular)
    }

    @Test func noPathIsOffline() {
        #expect(resolve(isConnected: false, connectionType: .none) == .offline)
    }

    // MARK: - Precedence: offline, cellular, scanning, manual, live

    @Test func offlineWinsOverEverything() {
        for type in ConnectionType.allCases {
            for isScanning in [false, true] {
                for interval in [0, 60] {
                    let state = resolve(isConnected: false, connectionType: type, isScanning: isScanning, autoRefreshInterval: interval)
                    #expect(state == .offline, "\(type) scanning=\(isScanning) interval=\(interval)")
                }
            }
        }
    }

    @Test func cellularWinsOverScanningAndManual() {
        for isScanning in [false, true] {
            for interval in [0, 60] {
                let state = resolve(connectionType: .cellular, isScanning: isScanning, autoRefreshInterval: interval)
                #expect(state == .cellular, "scanning=\(isScanning) interval=\(interval)")
            }
        }
    }

    @Test func scanningWinsOverManual() {
        for type in [ConnectionType.wifi, .ethernet, .none] {
            for interval in [0, 60] {
                let state = resolve(connectionType: type, isScanning: true, autoRefreshInterval: interval)
                #expect(state == .scanning, "\(type) interval=\(interval)")
            }
        }
    }

    // MARK: - What the badge shows

    @Test func eachStateHasItsWord() {
        let words = Dictionary(uniqueKeysWithValues: MonitoringBadgeState.allCases.map { ($0, $0.word) })
        #expect(words == [
            .offline: "OFFLINE",
            .cellular: "CELLULAR",
            .scanning: "SCANNING",
            .noGateway: "NO GATEWAY",
            .manual: "MANUAL",
            .live: "LIVE"
        ])
    }

    @Test func onlyLiveAndScanningPulse() {
        #expect(MonitoringBadgeState.allCases.filter(\.isPulsing) == [.scanning, .live])
    }

    /// Red with no path, grey when nothing runs by itself, green when it does.
    @Test func dotColourFollowsTheState() {
        let colours = Dictionary(uniqueKeysWithValues: MonitoringBadgeState.allCases.map { ($0, $0.status) })
        #expect(colours == [
            .offline: .offline,
            .cellular: .unknown,
            .scanning: .online,
            .noGateway: .offline,
            .manual: .unknown,
            .live: .online
        ])
    }
}
