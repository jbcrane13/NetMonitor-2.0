import Foundation
import NetMonitorCore

/// ViewModel for the Traceroute tool view
@MainActor
@Observable
final class TracerouteToolViewModel {
    // MARK: - Input Properties

    var host: String = "" {
        didSet {
            let trimmed = host.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty {
                TargetManager.shared.currentTarget = trimmed
            }
        }
    }

    var maxHops: Int = 30

    // MARK: - State Properties

    var isRunning: Bool = false
    /// What the last trace came to, and of which host; `host` may have been edited since.
    var report = TraceReport(host: "")
    var hops: [TracerouteHop] { report.hops }
    var errorMessage: String?

    // MARK: - Configuration

    let availableMaxHops = [15, 30, 64]

    // MARK: - Dependencies

    private let tracerouteService: any TracerouteServiceProtocol
    private let activityLog: ToolActivityLog
    /// The trace, or the request to another server after it.
    private var traceTask: Task<Void, Never>?

    init(
        tracerouteService: any TracerouteServiceProtocol = UITestGeoTrace.tracerouteService ?? TracerouteService(),
        initialHost: String? = nil,
        activityLog: ToolActivityLog = .shared
    ) {
        self.tracerouteService = tracerouteService
        self.activityLog = activityLog
        if let initialHost = initialHost {
            self.host = initialHost
        }
    }

    // MARK: - Computed Properties

    /// What the "Explain" card explains: the finished result on screen (#448).
    var insightRequest: InsightRequest? {
        isRunning ? nil : report.insight
    }

    var canStartTrace: Bool {
        !host.trimmingCharacters(in: .whitespaces).isEmpty && !isRunning
    }

    // MARK: - Actions

    func startTrace() {
        guard canStartTrace else { return }

        let trimmed = host.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty {
            TargetManager.shared.setTarget(trimmed)
        }

        clearResults()
        isRunning = true
        report = TraceReport(host: trimmed)

        traceTask = Task {
            // Stopped before it started: nothing is sent.
            guard !Task.isCancelled else { return }
            let stream = await tracerouteService.trace(
                host: trimmed,
                maxHops: maxHops,
                timeout: nil
            )

            for await event in stream {
                guard !Task.isCancelled else { break }
                report.add(event)
            }

            // A stopped trace was logged by `stopTrace`; what is on screen now may be the next one's (#751).
            guard !Task.isCancelled else { return }
            report.end()
            isRunning = false
            logResult()
        }
    }

    /// The user's tap on "Trace from another server": the only thing that sends the host to one (#811).
    func askRemote() {
        guard !isRunning, report.startAsking() else { return }
        traceTask = Task {
            let answer = await tracerouteService.traceRemotely(host: report.host, maxHops: maxHops)
            // Stopped: what is on screen now may be another trace.
            guard !Task.isCancelled else { return }
            report.take(answer)
            logResult()
        }
    }

    func stopTrace() {
        traceTask?.cancel()
        traceTask = nil
        // Cancelling the task ends this trace only; `stop()` could end the next one (#751).
        if isRunning { logResult() }
        isRunning = false
        if report.isAsking { report.take(nil) }
    }

    private func logResult() {
        activityLog.add(tool: "Traceroute", target: report.host, result: report.summary, success: !hops.isEmpty)
    }

    func clearResults() {
        stopTrace()
        report = TraceReport(host: "")
        errorMessage = nil
    }
}
