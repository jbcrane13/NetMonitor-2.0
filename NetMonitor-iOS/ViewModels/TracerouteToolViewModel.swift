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
    var hops: [TracerouteHop] = []
    /// The host `hops` were traced to; `host` may have been edited since.
    private(set) var tracedHost = ""
    var errorMessage: String?

    // MARK: - Configuration

    let availableMaxHops = [15, 30, 64]

    // MARK: - Dependencies

    private let tracerouteService: any TracerouteServiceProtocol
    private let activityLog: ToolActivityLog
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
        guard !isRunning, !hops.isEmpty else { return nil }
        return ToolInsightBuilder.traceroute(host: tracedHost, hops: hops)
    }

    var canStartTrace: Bool {
        !host.trimmingCharacters(in: .whitespaces).isEmpty && !isRunning
    }

    var completedHops: Int {
        hops.count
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
        tracedHost = trimmed

        traceTask = Task {
            // Stopped before it started: nothing is sent.
            guard !Task.isCancelled else { return }
            let stream = await tracerouteService.trace(
                host: host.trimmingCharacters(in: .whitespaces),
                maxHops: maxHops,
                timeout: nil
            )

            for await hop in stream {
                guard !Task.isCancelled else { break }
                hops.append(hop)
                if hops.count >= maxHops {
                    break
                }
            }

            // A stopped trace was logged by `stopTrace`; what is on screen now may be the next one's (#751).
            guard !Task.isCancelled else { return }
            isRunning = false

            activityLog.add(
                tool: "Traceroute",
                target: tracedHost,
                result: "\(hops.count) hops",
                success: !hops.isEmpty
            )
        }
    }

    func stopTrace() {
        traceTask?.cancel()
        traceTask = nil
        // Cancelling the task ends this trace only; `stop()` could end the next one (#751).
        if isRunning { activityLog.add(tool: "Traceroute", target: tracedHost, result: "\(hops.count) hops", success: !hops.isEmpty) }
        isRunning = false
    }

    func clearResults() {
        hops.removeAll()
        errorMessage = nil
    }
}
