import Foundation
import SwiftData
import NetMonitorCore
import os

// MARK: - Service Provider Protocol

protocol MonitorServiceProviding: Sendable {
    func createHTTPService() -> HTTPMonitorService
    func createTCPService() -> TCPMonitorService
    func createICMPService() -> ICMPMonitorService
}

struct DefaultMonitorServiceProvider: MonitorServiceProviding {
    func createHTTPService() -> HTTPMonitorService { HTTPMonitorService() }
    func createTCPService() -> TCPMonitorService { TCPMonitorService() }
    func createICMPService() -> ICMPMonitorService { ICMPMonitorService() }
}

/// One recorded check of a monitored target, for alert rules (#394).
struct TargetCheckOutcome: Equatable {
    let targetID: UUID
    let name: String
    let host: String
    let isReachable: Bool
    let latency: Double?
    /// Up (or unchecked) before, down now.
    let wentDown: Bool
    /// Down before, up now.
    var cameUp: Bool
    /// Where the Mac was when the check started (#628).
    var token: JoinToken?
    /// Checked at another router than the saved address (#1141): it is no saved device's check.
    var isElsewhere = false
}

// MARK: - MonitoringSession

@MainActor
@Observable
final class MonitoringSession {

    private(set) var isMonitoring: Bool = false
    private(set) var startTime: Date?
    private(set) var latestResults: [UUID: TargetMeasurement] = [:]
    /// Rolling buffer of the last N latency readings per target (for live sparklines).
    private(set) var recentLatencies: [UUID: [Double]] = [:]
    private static let maxLatencyHistory = 20
    private(set) var errorMessage: String?
    /// Called when a target goes from up (or unchecked) to down, after any retries (#403).
    var onTargetDown: (@MainActor (_ name: String, _ host: String, _ targetID: UUID) -> Void)?
    /// Called with every recorded check result, after any retries, for alert rules (#394).
    var onTargetResult: (@MainActor (TargetCheckOutcome) -> Void)?
    /// Asked before a check is recorded: the address the target's device has moved to, when the
    /// checked one is no longer its. That check is dropped and the target moved there (#450).
    var movedHost: (@MainActor (_ targetID: UUID, _ host: String) -> String?)?
    /// Asked before a check is recorded: the router the target follows, when it checked another one (#1141).
    var movedRouter: (@MainActor (_ target: NetworkTarget, _ host: String) -> String?)?
    /// Where a target that follows the router is checked. Its saved address stays.
    private var routers: [UUID: String] = [:]
    /// The routers each target left while they were down: back at one, its outage goes on or ends.
    private var leftDown: [UUID: Set<String>] = [:]
    /// Where the Mac is now, read as each check starts (#628).
    var joinToken: (@MainActor () -> JoinToken?)?
    /// Called when monitoring stops, so alert rules don't count the unchecked time (#450).
    var onMonitoringStopped: (@MainActor () -> Void)?

    private var monitoringTasks: [UUID: Task<Void, Never>] = [:]
    private var currentSessionRecord: SessionRecord?
    private var pruneTimer: Task<Void, Never>?

    private let modelContext: ModelContext
    private let httpService: any NetworkMonitorService
    private let icmpService: any NetworkMonitorService
    private let tcpService: any NetworkMonitorService
    private var defaults: UserDefaults = .standard

    init(
        modelContext: ModelContext,
        serviceProvider: MonitorServiceProviding = DefaultMonitorServiceProvider(),
        defaults: UserDefaults = .standard
    ) {
        self.modelContext = modelContext
        self.httpService = serviceProvider.createHTTPService()
        self.icmpService = serviceProvider.createICMPService()
        self.tcpService = serviceProvider.createTCPService()
        self.defaults = defaults
    }

    init(
        modelContext: ModelContext,
        httpService: HTTPMonitorService,
        icmpService: ICMPMonitorService,
        tcpService: TCPMonitorService
    ) {
        self.modelContext = modelContext
        self.httpService = httpService
        self.icmpService = icmpService
        self.tcpService = tcpService
    }

    /// Internal initialiser for unit testing. Accepts any `NetworkMonitorService` actors
    /// so tests can inject controllable stubs without hitting the real network.
    init(
        modelContext: ModelContext,
        anyHTTPService: any NetworkMonitorService,
        anyICMPService: any NetworkMonitorService,
        anyTCPService: any NetworkMonitorService,
        defaults: UserDefaults = .standard
    ) {
        self.modelContext = modelContext
        self.httpService = anyHTTPService
        self.icmpService = anyICMPService
        self.tcpService = anyTCPService
        self.defaults = defaults
    }

    // MARK: - Public API

    func startMonitoring() {
        guard !isMonitoring else { return }
        errorMessage = nil

        let descriptor = FetchDescriptor<NetworkTarget>(
            predicate: #Predicate { $0.isEnabled }
        )

        let targets: [NetworkTarget]
        do {
            targets = try modelContext.fetch(descriptor)
        } catch {
            errorMessage = "Failed to fetch targets: \(error.localizedDescription)"
            return
        }

        guard !targets.isEmpty else {
            errorMessage = "No enabled targets found. Add targets in the Targets section to start monitoring."
            return
        }

        isMonitoring = true
        startTime = Date()

        let sessionRecord = SessionRecord(startedAt: Date(), isActive: true)
        currentSessionRecord = sessionRecord
        modelContext.insert(sessionRecord)
        do {
            try modelContext.save()
        } catch {
            Logger.monitoring.error("Failed to save session: \(error)")
            errorMessage = "Failed to save monitoring session: \(error.localizedDescription)"
        }

        for target in targets {
            startMonitoringTarget(target)
        }

        pruneTimer = Task<Void, Never> { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3600))
                guard !Task.isCancelled else { return }
                if let self {
                    await self.pruneOldMeasurements()
                }
            }
        }
    }

    func stopMonitoring() {
        guard isMonitoring else { return }
        isMonitoring = false

        if let session = currentSessionRecord {
            do {
                let sessionID = session.id
                _ = try modelContext.fetch(FetchDescriptor<SessionRecord>(predicate: #Predicate { $0.id == sessionID }))
                session.stoppedAt = Date()
                session.isActive = false
                try modelContext.save()
            } catch {
                Logger.monitoring.error("Failed to save stop: \(error)")
                errorMessage = "Failed to save session stop: \(error.localizedDescription)"
            }
            currentSessionRecord = nil
        }

        pruneTimer?.cancel()
        pruneTimer = nil

        for task in monitoringTasks.values { task.cancel() }
        monitoringTasks.removeAll()
        onMonitoringStopped?()
    }

    /// Drops the latest results, for when their targets are deleted: `stopMonitoring()` keeps them.
    func forgetResults() {
        latestResults = [:]
        recentLatencies = [:]
    }

    /// Stops monitoring and waits for all background tasks to finish.
    /// Use in tests to prevent SwiftData crashes from dangling task references.
    func stopMonitoringAndWait() async {
        let tasks = monitoringTasks.values.map { $0 }
        stopMonitoring()
        for task in tasks {
            _ = await task.result
        }
    }

    /// Starts checking a target added while monitoring runs; `startMonitoring()` only reads the
    /// targets that existed when it started (#450).
    func monitorAddedTarget(_ target: NetworkTarget) {
        guard isMonitoring, target.isEnabled, monitoringTasks[target.id] == nil else { return }
        startMonitoringTarget(target)
    }

    /// Points a target at a new address, such as the new address of the device a rule linked it
    /// to (#450), and restarts its checks there.
    func moveTarget(_ targetID: UUID, to host: String) {
        let descriptor = FetchDescriptor<NetworkTarget>(predicate: #Predicate { $0.id == targetID })
        guard let target = try? modelContext.fetch(descriptor).first, target.host != host else { return }
        target.host = host
        latestResults[targetID] = nil
        do {
            try modelContext.save()
        } catch {
            Logger.monitoring.error("Failed to move a target: \(error, privacy: .public)")
        }
        if monitoringTasks[targetID] != nil {
            startMonitoringTarget(target)
        }
    }

    /// The saved, enabled targets. A target deleted or turned off since monitoring started is not
    /// among them, though its check loop runs until monitoring restarts. While the store can't be
    /// read, the targets being checked: an empty set would silence every rule (#949).
    func activeTargetIDs() -> Set<UUID> {
        let descriptor = FetchDescriptor<NetworkTarget>(predicate: #Predicate { $0.isEnabled })
        do {
            return try Set(modelContext.fetch(descriptor).map(\.id))
        } catch let error as NSError {
            Logger.monitoring.error("Couldn't read the targets (\(error.domain, privacy: .public) \(error.code))")
            return Set(monitoringTasks.keys)
        }
    }

    /// Whether the target is checked at another address than its saved one (#1141).
    func isElsewhere(_ target: NetworkTarget) -> Bool { routers[target.id].map { $0 != target.host } ?? false }

    func latestMeasurement(for targetID: UUID) -> TargetMeasurement? {
        latestResults[targetID]
    }

    var onlineTargetCount: Int {
        latestResults.values.filter { $0.isReachable }.count
    }

    var offlineTargetCount: Int {
        latestResults.values.filter { !$0.isReachable }.count
    }

    var averageLatencyString: String {
        let latencies = latestResults.values.compactMap { $0.latency }
        guard !latencies.isEmpty else { return "—" }
        let avg = latencies.reduce(0, +) / Double(latencies.count)
        return "\(Int(avg))ms"
    }

    // MARK: - Private

    private func startMonitoringTarget(_ target: NetworkTarget) {
        monitoringTasks[target.id]?.cancel()
        let task = Task<Void, Never> { [weak self] in
            if let self {
                await self.monitorTarget(target)
            }
        }
        monitoringTasks[target.id] = task
    }

    private func monitorTarget(_ target: NetworkTarget) async {
        if latestResults[target.id] == nil, let router = movedRouter?(target, routers[target.id] ?? target.host) { routers[target.id] = router }
        while !Task.isCancelled && isMonitoring {
            let service = switch target.targetProtocol {
            case .http, .https: httpService
            case .icmp: icmpService
            case .tcp: tcpService
            }

            let req = TargetCheckRequest(
                id: target.id,
                host: routers[target.id] ?? target.host,
                port: target.port,
                targetProtocol: target.targetProtocol,
                timeout: target.timeout
            )

            let token = joinToken?()
            let measurement = await checkWithRetry(service: service, request: req)
            // A check cut short by stopping monitoring isn't a failure: drop it, so it is
            // neither recorded nor alerted as down (#403).
            guard !Task.isCancelled, isMonitoring else { return }
            updateMeasurement(measurement, for: target, token: token)

            try? await Task.sleep(for: .seconds(target.checkInterval))
        }
    }

    /// Runs the check, retrying failures per the "Retry failed checks" setting so a target
    /// is marked down only after the configured number of consecutive failures (#392).
    /// Only the final result is recorded.
    private func checkWithRetry(
        service: any NetworkMonitorService,
        request: TargetCheckRequest
    ) async -> TargetMeasurement {
        let policy = CheckRetryPolicy(defaults: defaults)
        var failures = 0
        while true {
            let measurement: TargetMeasurement
            do {
                let result = try await service.check(request: request)
                measurement = TargetMeasurement(
                    latency: result.latency,
                    isReachable: result.isReachable,
                    errorMessage: result.errorMessage
                )
            } catch {
                measurement = TargetMeasurement(
                    latency: nil,
                    isReachable: false,
                    errorMessage: error.localizedDescription
                )
            }
            if measurement.isReachable {
                return measurement
            }
            failures += 1
            guard policy.shouldRetry(afterConsecutiveFailures: failures), !Task.isCancelled else {
                return measurement
            }
        }
    }

    @MainActor
    private func updateMeasurement(_ measurement: TargetMeasurement, for target: NetworkTarget, token: JoinToken?) {
        // A check of an address the target's device has left may be of another device: it is
        // neither recorded nor alerted, and the target follows its device.
        if let host = movedHost?(target.id, target.host) {
            moveTarget(target.id, to: host)
            return
        }
        let host = routers[target.id] ?? target.host
        if let router = movedRouter?(target, host) {
            if latestResults[target.id]?.isReachable == false { leftDown[target.id, default: []].insert(host) }
            (latestResults[target.id], recentLatencies[target.id]) = (nil, nil)
            routers[target.id] = router // checked at its next turn: back home, the home devices load first
            return
        }
        let previous = latestResults[target.id]
        let wasLeftDown = leftDown[target.id]?.remove(host) != nil
        let wasDown = previous.map { !$0.isReachable } ?? wasLeftDown
        latestResults[target.id] = measurement
        if !measurement.isReachable, !wasDown {
            onTargetDown?(target.name, host, target.id)
        }
        onTargetResult?(TargetCheckOutcome(
            targetID: target.id,
            name: target.name,
            host: host,
            isReachable: measurement.isReachable,
            latency: measurement.latency,
            wentDown: !measurement.isReachable && !wasDown,
            cameUp: measurement.isReachable && wasDown,
            token: token,
            isElsewhere: host != target.host
        ))

        // Maintain rolling latency history for live sparklines
        if let latency = measurement.latency {
            var history = recentLatencies[target.id] ?? []
            history.append(latency)
            if history.count > Self.maxLatencyHistory {
                history.removeFirst()
            }
            recentLatencies[target.id] = history
        }

        do {
            // After a failed read, changing a saved row ends the app instead of throwing. Read the row first, here and on stop (#949).
            let targetID = target.id
            _ = try modelContext.fetch(FetchDescriptor<NetworkTarget>(predicate: #Predicate { $0.id == targetID }))
            measurement.target = target
            modelContext.insert(measurement)
            try modelContext.save()
        } catch {
            Logger.monitoring.error("Failed to save measurement: \(error)")
            errorMessage = "Failed to save measurement: \(error.localizedDescription)"
        }
    }

    /// Deletes history older than the "Keep measurement history" setting: target
    /// measurements, stopped monitoring sessions and timeline events (#395).
    @MainActor
    func pruneOldMeasurements(
        eventService: any NetworkEventServiceProtocol = NetworkEventService.shared,
        healthHistory: HealthScoreHistoryStore = .shared,
        now: Date = Date(),
        exportStatus: DataExportStatus = .shared
    ) {
        // An export reads the history window by window; the next hourly run or launch prunes it.
        guard !exportStatus.isRunning, let cutoffDate = HistoryRetention.current(in: defaults).cutoff(now: now) else { return }
        do {
            // The batch delete misses readings whose save failed: they are only in the context, and the save below would write them (#953).
            for case let old as TargetMeasurement in modelContext.insertedModelsArray where old.timestamp < cutoffDate { modelContext.delete(old) }
            try modelContext.delete(model: TargetMeasurement.self, where: #Predicate { $0.timestamp < cutoffDate })
            try modelContext.save()
        } catch {
            Logger.data.error("Failed to prune measurements: \(error)")
        }
        // A session still running is kept however old it is. A finished session ages from
        // when it stopped, so one that ran across the cutoff is kept.
        let sessionDescriptor = FetchDescriptor<SessionRecord>(
            predicate: #Predicate { !$0.isActive }
        )
        do {
            let old = try modelContext.fetch(sessionDescriptor)
                .filter { ($0.stoppedAt ?? $0.startedAt) < cutoffDate }
            for session in old { modelContext.delete(session) }
            if !old.isEmpty {
                try modelContext.save()
            }
        } catch {
            Logger.data.error("Failed to prune sessions: \(error)")
        }
        eventService.removeEvents(olderThan: cutoffDate)
        healthHistory.removeSamples(olderThan: cutoffDate)
    }
}

/// Saves a target the user added and, while monitoring runs, starts checking it at once (#563).
@MainActor
enum TargetAdder {
    static func add(_ target: NetworkTarget, to context: ModelContext, session: MonitoringSession?) throws {
        context.insert(target)
        try context.save()
        session?.monitorAddedTarget(target)
    }
}
