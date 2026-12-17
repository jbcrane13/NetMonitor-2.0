import Foundation
import NetMonitorCore
import WidgetKit

/// What the refresh and sync tasks reach beyond the scheduler. Tests replace each part, so a
/// task can run to its end without the network, the app's store or the widgets.
@MainActor
struct BackgroundTaskEnvironment {
    var gatewayService: any GatewayServiceProtocol = GatewayService()
    var publicIPService: any PublicIPServiceProtocol = PublicIPService()
    var widgetDefaults = UserDefaults(suiteName: AppSettings.appGroupSuiteName) ?? .standard
    var joinClock: NetworkJoinClock = .shared
    /// nil runs the checks against the app's saved targets.
    var checkMonitoringTargets: (@MainActor () async -> Void)?
    /// nil measures and saves a health sample.
    var recordHealthSample: (@MainActor (_ isCancelled: () -> Bool) async -> Void)?
    var reloadWidgets: @MainActor () -> Void = { WidgetCenter.shared.reloadAllTimelines() }
}

extension BackgroundTaskService {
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
