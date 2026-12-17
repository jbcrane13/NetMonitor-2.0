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
    var networkIdentity: @Sendable () -> String = { GatewayService.localAddresses() }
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
    /// Taken before the run measures anything. The join clock also moves on a resume, so a
    /// run's answers are another network's only when the phone's addresses have changed too.
    let join: JoinToken
    let addresses: String
    let expiry = BackgroundTaskExpiry()
}

extension BackgroundTaskService {
    func startWidgetRun(in environment: BackgroundTaskEnvironment) -> WidgetRun {
        widgetRunsStarted += 1
        return WidgetRun(
            number: widgetRunsStarted, join: environment.joinClock.token(for: nil), addresses: environment.networkIdentity()
        )
    }

    /// Writes what `run` found to the widget's defaults and returns the routed gateway it
    /// saved. Writes nothing when the task has expired, when the phone has changed network
    /// since the run started, or when a run that started later has already published: its
    /// snapshot is the newer one (#722).
    func publishWidgetSnapshot(
        of run: WidgetRun, in environment: BackgroundTaskEnvironment, publicIP: String? = nil
    ) -> (published: Bool, router: GatewayInfo?) {
        let sameNetwork = environment.joinClock.isCurrent(run.join) || environment.networkIdentity() == run.addresses
        guard sameNetwork, run.number > lastWidgetRunPublished else { return (false, nil) }
        // A guessed host may not be the router: its latency is not the widget's gateway latency.
        let router = environment.gatewayService.detection?.routedGateway
        let published = run.expiry.unlessExpired {
            lastWidgetRunPublished = run.number
            let defaults = environment.widgetDefaults
            let networkMonitor = NetworkMonitorService.shared
            defaults.set(networkMonitor.isConnected, forKey: AppSettings.Keys.widgetIsConnected)
            defaults.set(networkMonitor.connectionType.displayName, forKey: AppSettings.Keys.widgetConnectionType)
            // No routed gateway, or one that did not answer, removes the last value.
            defaults.set(router?.latencyText, forKey: AppSettings.Keys.widgetGatewayLatency)
            if let publicIP {
                defaults.set(publicIP, forKey: AppSettings.Keys.widgetPublicIP)
            }
        }
        return (published, published ? router : nil)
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
