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
        autoRefreshInterval: Int = 60,
        gatewayFound: Bool? = true
    ) -> MonitoringBadgeState {
        .resolve(
            isConnected: isConnected,
            connectionType: connectionType,
            isScanning: isScanning,
            autoRefreshInterval: autoRefreshInterval,
            gatewayFound: gatewayFound
        )
    }

    private static let gatewayResults: [Bool?] = [nil, true, false]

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

    @Test func aRefreshThatFoundNoGatewayIsNoGateway() {
        #expect(resolve(gatewayFound: false) == .noGateway)
    }

    @Test func beforeTheFirstRefreshFinishesNothingHasFailed() {
        #expect(resolve(gatewayFound: nil) == .live)
        #expect(resolve(autoRefreshInterval: 0, gatewayFound: nil) == .manual)
    }

    // MARK: - Precedence: offline, cellular, scanning, no gateway, manual, live

    @Test func offlineWinsOverEverything() {
        for type in ConnectionType.allCases {
            for isScanning in [false, true] {
                for interval in [0, 60] {
                    for gatewayFound in Self.gatewayResults {
                        let state = resolve(
                            isConnected: false, connectionType: type, isScanning: isScanning,
                            autoRefreshInterval: interval, gatewayFound: gatewayFound
                        )
                        #expect(state == .offline, "\(type) scanning=\(isScanning) interval=\(interval) gateway=\(String(describing: gatewayFound))")
                    }
                }
            }
        }
    }

    @Test func cellularWinsOverScanningNoGatewayAndManual() {
        for isScanning in [false, true] {
            for interval in [0, 60] {
                for gatewayFound in Self.gatewayResults {
                    let state = resolve(
                        connectionType: .cellular, isScanning: isScanning,
                        autoRefreshInterval: interval, gatewayFound: gatewayFound
                    )
                    #expect(state == .cellular, "scanning=\(isScanning) interval=\(interval) gateway=\(String(describing: gatewayFound))")
                }
            }
        }
    }

    @Test func scanningWinsOverNoGatewayAndManual() {
        for type in [ConnectionType.wifi, .ethernet, .none] {
            for interval in [0, 60] {
                for gatewayFound in Self.gatewayResults {
                    let state = resolve(
                        connectionType: type, isScanning: true,
                        autoRefreshInterval: interval, gatewayFound: gatewayFound
                    )
                    #expect(state == .scanning, "\(type) interval=\(interval) gateway=\(String(describing: gatewayFound))")
                }
            }
        }
    }

    @Test func noGatewayWinsOverManual() {
        #expect(resolve(autoRefreshInterval: 0, gatewayFound: false) == .noGateway)
    }

    // MARK: - What the badge shows

    @Test func wordsAreShortAndDistinct() {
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

    /// Red with no path, orange for a failed refresh, grey when nothing runs by itself, green when it does.
    @Test func dotColourFollowsTheState() {
        let colours = Dictionary(uniqueKeysWithValues: MonitoringBadgeState.allCases.map { ($0, $0.status) })
        #expect(colours == [
            .offline: .offline,
            .cellular: .unknown,
            .scanning: .online,
            .noGateway: .idle,
            .manual: .unknown,
            .live: .online
        ])
    }
}
