import Foundation
import NetMonitorCore
import os
import WidgetKit

/// What the refresh and sync tasks reach beyond the scheduler. Tests replace each part, so a
/// task can run to its end without the network, the app's store or the widgets.
@MainActor
struct BackgroundTaskEnvironment {
    var gatewayService: any GatewayServiceProtocol = GatewayService()
    var publicIPService: any PublicIPServiceProtocol = PublicIPService()
    var widgetDefaults = UserDefaults(suiteName: AppSettings.appGroupSuiteName) ?? .standard
    var joinClock: NetworkJoinClock = .shared
    /// What the app can read of which network the phone is on.
    var networkIdentity: @Sendable () -> NetworkEvidence = { GatewayService.evidenceNow() }
    /// nil runs the checks against the app's saved targets.
    var checkMonitoringTargets: (@MainActor () async -> Void)?
    /// nil measures and saves a health sample.
    var recordHealthSample: (@MainActor (_ isCancelled: () -> Bool) async -> Void)?
    var reloadWidgets: @MainActor () -> Void = { WidgetCenter.shared.reloadAllTimelines() }
}

/// Whether iOS has expired a background task. The expiration handler records it at once, on
/// whatever thread iOS calls it, and a write to the widget happens under the same lock: so a
/// task that has expired writes nothing, and an expiry during a write waits for it (#722).
final class BackgroundTaskExpiry: Sendable {
    private let expired = OSAllocatedUnfairLock(initialState: false)

    var isExpired: Bool {
        expired.withLock { $0 }
    }

    func expire() {
        expired.withLock { $0 = true }
    }

    /// Runs `write` unless the task has expired; false when it has.
    func unlessExpired(_ write: () -> Void) -> Bool {
        expired.withLockUnchecked { expired in
            guard !expired else { return false }
            write()
            return true
        }
    }
}

/// One run of the refresh or sync task, as far as the widget is concerned.
struct WidgetRun {
    /// Runs are numbered as they start.
    let number: Int
    /// Taken before the run measures anything. A run writes only under this same join: after
    /// any join the phone may have been on another network for part of the run.
    let join: JoinToken
    /// What could be read of the network the run started on. It says whether what the widget
    /// already holds is this network's.
    let network: NetworkEvidence
    let expiry = BackgroundTaskExpiry()
}

extension BackgroundTaskService {
    func startWidgetRun(in environment: BackgroundTaskEnvironment) -> WidgetRun {
        widgetRunsStarted += 1
        return WidgetRun(
            number: widgetRunsStarted, join: environment.joinClock.token(for: nil), network: environment.networkIdentity()
        )
    }

    /// Writes what `run` found to the widget's defaults and returns the routed gateway it
    /// saved. The widget shows one network (#722); what can be read of the network is
    /// compared part by part (`NetworkEvidence`):
    /// - a run writes nothing once its task has expired, after any join since it started, or
    ///   when any part of the network reads differently now from when it started;
    /// - of two runs, the one that started later holds the newer measurement, and an older one
    ///   never writes over it. An overtaken sync may still add the public IP it fetched, but
    ///   only under its own join and with proof: every part of its network readable and equal
    ///   to the saved snapshot's;
    /// - a run with no public IP of its own keeps the saved one on proof of the same network,
    ///   or, under the join the snapshot was saved under, while no readable part differs.
    ///   Otherwise it removes it.
    func publishWidgetSnapshot(
        of run: WidgetRun, in environment: BackgroundTaskEnvironment, publicIP: String? = nil
    ) -> (published: Bool, router: GatewayInfo?) {
        guard environment.joinClock.isCurrent(run.join), run.network.compared(to: environment.networkIdentity()) != .different else {
            return (false, nil)
        }
        let defaults = environment.widgetDefaults
        let savedNetwork = NetworkEvidence(saved: defaults.string(forKey: AppSettings.Keys.widgetNetwork))
        let continuity = run.network.compared(to: savedNetwork)
        let savedUnderThisJoin = lastWidgetPublishJoin == run.join
        let isNewest = run.number > lastWidgetRunPublished
        let addsPublicIP = publicIP != nil && run.number > lastPublicIPRunPublished && savedUnderThisJoin && continuity == .same
        guard isNewest || addsPublicIP else { return (false, nil) }
        let savedIsThisNetworks = continuity == .same || (savedUnderThisJoin && continuity == .unknown)
        // A guessed host may not be the router: its latency is not the widget's gateway latency.
        let router = environment.gatewayService.detection?.routedGateway
        let published = run.expiry.unlessExpired {
            if isNewest {
                lastWidgetRunPublished = run.number
                lastWidgetPublishJoin = run.join
                let networkMonitor = NetworkMonitorService.shared
                defaults.set(networkMonitor.isConnected, forKey: AppSettings.Keys.widgetIsConnected)
                defaults.set(networkMonitor.connectionType.displayName, forKey: AppSettings.Keys.widgetConnectionType)
                // No routed gateway, or one that did not answer, removes the last value.
                defaults.set(router?.latencyText, forKey: AppSettings.Keys.widgetGatewayLatency)
                defaults.set(run.network.saved, forKey: AppSettings.Keys.widgetNetwork)
                if publicIP == nil, !savedIsThisNetworks {
                    defaults.removeObject(forKey: AppSettings.Keys.widgetPublicIP)
                }
            }
            if let publicIP {
                lastPublicIPRunPublished = run.number
                defaults.set(publicIP, forKey: AppSettings.Keys.widgetPublicIP)
            }
        }
        return (published, published && isNewest ? router : nil)
    }

    func checkMonitoringTargets(in environment: BackgroundTaskEnvironment) async {
        if let check = environment.checkMonitoringTargets {
            await check()
        } else {
            await checkMonitoringTargets()
        }
    }

    func recordHealthSample(in environment: BackgroundTaskEnvironment, isCancelled: () -> Bool) async {
        if let record = environment.recordHealthSample {
            await record(isCancelled)
        } else {
            await recordHealthSample(isCancelled: isCancelled)
        }
    }
}
