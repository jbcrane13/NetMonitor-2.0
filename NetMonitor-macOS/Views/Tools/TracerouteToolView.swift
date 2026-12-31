import SwiftUI
import NetMonitorCore

struct TracerouteToolView: View {
    @Environment(\.appAccentColor) private var accentColor
    @State private var host = ""
    @State private var maxHops = 30
    @AppStorage("netmonitor.lastUsedTarget") private var lastUsedTarget: String = ""
    @State private var isRunning = false
    /// What the last trace came to, and of which host; `host` may have been edited since.
    @State private var report = TraceReport(host: "")
    @State private var errorMessage: String?
    /// The trace, or the request to another server after it.
    @State private var tracerouteTask: Task<Void, Never>?

    private let service: any TracerouteServiceProtocol
    /// A test sets its own.
    var insightService: any InsightServiceProtocol = InsightService.shared

    /// Tests pass their own `service`.
    init(service: any TracerouteServiceProtocol = UITestTraceroute.service ?? TracerouteService()) {
        self.service = service
    }

    var body: some View {
        ToolSheetContainer(
            title: "Traceroute",
            iconName: "point.topleft.down.to.point.bottomright.curvepath",
            closeAccessibilityID: "traceroute_button_close",
            inputArea: { inputArea },
            outputArea: { outputArea },
            footerContent: { footer }
        )
        .explaining(insightRequest, screen: "traceroute", by: insightService)
        .onAppear {
            if host.isEmpty && !lastUsedTarget.isEmpty {
                host = lastUsedTarget
            }
        }
        .onDisappear { stopTraceroute() }
    }

    private var inputArea: some View {
        HStack(spacing: 12) {
            TextField("Hostname or IP address", text: $host)
                .textFieldStyle(.roundedBorder)
                .onSubmit { runTraceroute() }
                .disabled(isRunning)
                .accessibilityIdentifier("traceroute_textfield_host")

            Picker("Max Hops", selection: $maxHops) {
                Text("15").tag(15)
                Text("30").tag(30)
                Text("64").tag(64)
            }
            .fixedSize()
            .disabled(isRunning)
            .accessibilityIdentifier("traceroute_picker_hops")

            // Stop ends a trace, and a request to another server.
            let isBusy = isRunning || report.isAsking
            Button(isBusy ? "Stop" : "Trace") {
                if isBusy {
                    stopTraceroute()
                } else {
                    runTraceroute()
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(host.isEmpty && !isBusy)
            .accessibilityIdentifier("traceroute_button_run")
        }
        .padding()
    }

    private var outputArea: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // Not lazy: when silent rows at the end fold into one line, a lazy stack leaves the page scrolled past its end.
                VStack(alignment: .leading, spacing: 4) {
                    if report.isEmpty && errorMessage == nil && !isRunning {
                        Text("Enter a hostname to trace the network path")
                            .foregroundStyle(MacTheme.Colors.labelTertiary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, 40)
                    } else {
                        if let origin = report.origin {
                            // Not `host`: the field may have been edited since.
                            Text("Route to \(report.host)").font(.headline)
                            Text(origin).accessibilityIdentifier("traceroute_text_origin")
                            note // Its rows come all at once, and may not fit: below them, nobody would see that some were left out.
                        }
                        // A real container, so the list id doesn't replace each row's id (#640).
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(report.rows) { hop in
                                hopRow(hop).id(hop.id)
                            }
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel("Traceroute Hops")
                        .accessibilityIdentifier("traceroute_section_hops")
                        if report.origin == nil { note }
                        if let error = errorMessage {
                            Text(error)
                                .font(.system(.body, design: .monospaced))
                                .foregroundStyle(.red)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .background(MacTheme.Colors.subtleBackground)
            // Also at the end: the "Explain" strip and a line below the last hop take room then (#1172).
            .onChange(of: [report.rows.count, isRunning ? 1 : 0]) { _, _ in
                // Another server's rows come all at once: who traced them stays in view above.
                if report.origin == nil, let lastHop = report.rows.last {
                    proxy.scrollTo(lastHop.id, anchor: report.texts.isEmpty ? .bottom : .center) // The line below it fits, too.
                }
            }
        }
    }

    /// What there is to say apart from the rows, and the offer to ask another server.
    @ViewBuilder
    private var note: some View {
        if !report.texts.isEmpty {
            Text(report.texts.joined(separator: "\n")).accessibilityIdentifier("traceroute_text_unknown")
        }
        if let offer = report.offer {
            Text(offer)
                .foregroundStyle(MacTheme.Colors.labelSecondary)
                .padding(.top, 8)
                .accessibilityIdentifier("traceroute_text_offer")
            Button("Trace from another server") { askRemote() }
                .accessibilityLabel("Trace from another server. \(offer)")
                .accessibilityIdentifier("traceroute_button_askRemote")
        }
    }

    private func hopRow(_ hop: TracerouteHop) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(String(format: "%2d", hop.hopNumber))
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(MacTheme.Colors.labelTertiary)
                .frame(width: 25, alignment: .trailing)

            if hop.isTimeout {
                Text("* * *")
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(.orange)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(hop.hostname ?? hop.ipAddress ?? "unknown")
                            .font(.system(.body, design: .monospaced))

                        if let ip = hop.ipAddress, hop.hostname != nil {
                            Text("(\(ip))")
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(MacTheme.Colors.labelTertiary)
                        }
                    }

                    if !hop.times.isEmpty {
                        Text(hop.times.map { String(format: "%.2f ms", $0) }.joined(separator: "  "))
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(accentColor)
                    }
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityIdentifier("traceroute_row_\(hop.hopNumber)")
    }

    /// What the "Explain" strip explains: the finished result on screen (#448).
    private var insightRequest: InsightRequest? {
        isRunning ? nil : report.insight
    }

    private var footer: some View {
        HStack {
            if isRunning {
                ProgressView().scaleEffect(0.7)
                Text("Tracing route to \(host)...").foregroundStyle(MacTheme.Colors.labelSecondary)
            } else if !report.isEmpty, report.hops.isEmpty || report.origin != nil {
                Text(report.summary).foregroundStyle(MacTheme.Colors.labelSecondary)
            } else if !report.isEmpty {
                // Every hop counts, also the silent ones at the end that aren't listed.
                let successfulHops = report.hops.filter { !$0.isTimeout }.count
                if report.targetID != nil {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityIdentifier("traceroute_image_completed")
                }
                Text("\(successfulHops)/\(report.hops.count) hops completed").foregroundStyle(MacTheme.Colors.labelSecondary)
            } else if errorMessage != nil {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text("Trace failed").foregroundStyle(MacTheme.Colors.labelSecondary)
            } else {
                Text("Trace the path to any host").foregroundStyle(MacTheme.Colors.labelSecondary)
            }

            Spacer()

            if !report.isEmpty && !isRunning {
                Button("Clear") {
                    stopTraceroute()
                    report = TraceReport(host: "")
                    errorMessage = nil
                }
                .accessibilityIdentifier("traceroute_button_clear")
            }
        }
        .padding()
    }

    private func runTraceroute() {
        guard !host.isEmpty else { return }
        stopTraceroute()
        lastUsedTarget = host
        report = TraceReport(host: host.trimmingCharacters(in: .whitespacesAndNewlines))
        isRunning = true
        errorMessage = nil

        tracerouteTask = Task {
            // Stopped before it started: nothing is sent (#751).
            guard !Task.isCancelled else { return }
            let stream = await service.trace(
                host: report.host,
                maxHops: maxHops,
                timeout: nil
            )
            for await event in stream {
                guard !Task.isCancelled else { break }
                report.add(event)
            }
            guard !Task.isCancelled else { return }
            report.end()
            isRunning = false
        }
    }

    /// The user's click on "Trace from another server": the only thing that sends the host to one (#811).
    private func askRemote() {
        guard !isRunning, report.startAsking() else { return }
        tracerouteTask = Task {
            let answer = await service.traceRemotely(host: report.host, maxHops: maxHops)
            // Stopped: what is on screen now may be another trace.
            guard !Task.isCancelled else { return }
            report.take(answer)
        }
    }

    private func stopTraceroute() {
        tracerouteTask?.cancel()
        tracerouteTask = nil
        // Cancelling the task ends this trace only; `stop()` could end the next one (#751).
        isRunning = false
        if report.isAsking { report.take(nil) }
    }
}

#Preview { TracerouteToolView() }
