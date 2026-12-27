import Foundation
import NetMonitorCore
import SwiftData
import os

/// Service for exporting app data to JSON and CSV formats
enum DataExportService {
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.blakemiller.netmonitor", category: "DataExportService")

    enum ExportFormat: String, CaseIterable {
        case json = "JSON"
        case csv = "CSV"
        case pdf = "PDF"

        var fileExtension: String {
            rawValue.lowercased()
        }

        var mimeType: String {
            switch self {
            case .json: "application/json"
            case .csv: "text/csv"
            case .pdf: "application/pdf"
            }
        }
    }

    // MARK: - PDF Report Export

    /// Generates a full-network PDF report combining devices, tool results, and speed tests.
    /// Where the on-device model is available it first writes an executive summary from the
    /// app's digest of the same records (#453); when it is unavailable, fails, takes longer
    /// than `summaryTimeout` or states a number not in the digest, the report has no summary page.
    /// Pass complete groups: both count and list devices, not rows (#594).
    @MainActor
    static func exportFullReportAsPDF(
        devices: [LocalDevice],
        toolResults: [ToolResult],
        speedTests: [SpeedTestResult],
        insightService: any InsightServiceProtocol = PhoneInsight.shared,
        summaryTimeout: Duration = .seconds(20),
        now: Date = Date(),
        presence: PresenceSnapshot
    ) async -> Data? {
        var executiveSummary: PDFReportGenerator.ExecutiveSummary?
        if let request = ReportSummaryBuilder.request(
            devices: devices, toolResults: toolResults, speedTests: speedTests, presence: presence, now: now
        ),
           let answer = await InsightSummarizer.outcome(for: request, service: insightService, timeout: summaryTimeout).answer {
            executiveSummary = PDFReportGenerator.ExecutiveSummary(text: answer.text, keyPoints: request.observations, source: answer.source)
        }
        return PDFReportGenerator.generateNetworkReport(
            devices: devices,
            toolResults: toolResults,
            speedTests: speedTests,
            presence: presence,
            executiveSummary: executiveSummary
        )
    }

    // MARK: - Tool Results Export

    static func exportToolResults(_ results: [ToolResult], format: ExportFormat) -> Data? {
        switch format {
        case .json:
            return exportToolResultsJSON(results)
        case .csv:
            return exportToolResultsCSV(results)
        case .pdf:
            return nil
        }
    }

    private static func exportToolResultsJSON(_ results: [ToolResult]) -> Data? {
        let items = results.map { result in
            [
                "id": result.id.uuidString,
                "toolType": result.toolType.rawValue,
                "target": result.target,
                "timestamp": ISO8601DateFormatter().string(from: result.timestamp),
                "duration": String(result.duration),
                "success": String(result.success),
                "summary": result.summary,
                "details": result.details,
                "errorMessage": result.errorMessage ?? ""
            ]
        }
        return try? JSONSerialization.data(withJSONObject: items, options: [.prettyPrinted, .sortedKeys])
    }

    private static func exportToolResultsCSV(_ results: [ToolResult]) -> Data? {
        var csv = "id,toolType,target,timestamp,duration,success,summary,details,errorMessage\n"
        let formatter = ISO8601DateFormatter()
        for result in results {
            csv += "\(csvEscape(result.id.uuidString)),\(csvEscape(result.toolType.rawValue)),\(csvEscape(result.target)),"
            csv += "\(csvEscape(formatter.string(from: result.timestamp))),\(result.duration),\(result.success),"
            csv += "\(csvEscape(result.summary)),\(csvEscape(result.details)),\(csvEscape(result.errorMessage ?? ""))\n"
        }
        return csv.data(using: .utf8)
    }

    // MARK: - Speed Test Results Export

    static func exportSpeedTests(_ results: [SpeedTestResult], format: ExportFormat) -> Data? {
        switch format {
        case .json:
            return exportSpeedTestsJSON(results)
        case .csv:
            return exportSpeedTestsCSV(results)
        case .pdf:
            return nil
        }
    }

    private static func exportSpeedTestsJSON(_ results: [SpeedTestResult]) -> Data? {
        let items = results.map { result in
            [
                "id": result.id.uuidString,
                "timestamp": ISO8601DateFormatter().string(from: result.timestamp),
                "downloadSpeed": String(result.downloadSpeed),
                "uploadSpeed": String(result.uploadSpeed),
                "latency": String(result.latency),
                "jitter": result.jitter.map { String($0) } ?? "",
                "serverName": result.serverName ?? "",
                "connectionType": result.connectionType.rawValue,
                "success": String(result.success)
            ]
        }
        return try? JSONSerialization.data(withJSONObject: items, options: [.prettyPrinted, .sortedKeys])
    }

    private static func exportSpeedTestsCSV(_ results: [SpeedTestResult]) -> Data? {
        var csv = "id,timestamp,downloadSpeed,uploadSpeed,latency,jitter,serverName,connectionType,success\n"
        let formatter = ISO8601DateFormatter()
        for result in results {
            csv += "\(csvEscape(result.id.uuidString)),\(csvEscape(formatter.string(from: result.timestamp))),"
            csv += "\(result.downloadSpeed),\(result.uploadSpeed),\(result.latency),"
            csv += "\(result.jitter.map { String($0) } ?? ""),\(csvEscape(result.serverName ?? "")),"
            csv += "\(csvEscape(result.connectionType.rawValue)),\(result.success)\n"
        }
        return csv.data(using: .utf8)
    }

    // MARK: - Devices Export

    /// One record per device (#594): a group of interfaces is one, with the primary's identity and
    /// the current member's address. Pass complete groups.
    static func exportDevices(_ devices: [LocalDevice], format: ExportFormat) -> Data? {
        switch format {
        case .json:
            return exportDevicesJSON(DeviceGroups.project(devices))
        case .csv:
            return DeviceExport.csv(DeviceGroups.project(devices))
        case .pdf:
            return nil
        }
    }

    private static func exportDevicesJSON(_ devices: [DeviceProjection]) -> Data? {
        let formatter = ISO8601DateFormatter()
        let items: [[String: Any]] = devices.map { device in
            let primary = device.primary, current = device.current
            var item: [String: Any] = [
                "id": device.id.uuidString,
                "ipAddress": current.ipAddress,
                "macAddress": current.macAddress,
                "hostname": DeviceExport.hostname(device),
                "vendor": DeviceExport.vendor(device),
                "deviceType": primary.deviceType.rawValue,
                "customName": primary.customName ?? "",
                "status": DeviceExport.status(device).rawValue,
                "lastLatency": current.lastLatency.map { String($0) } ?? "",
                "isGateway": String(device.members.contains(where: \.isGateway)),
                "firstSeen": formatter.string(from: DeviceExport.firstSeen(device)),
                "lastSeen": formatter.string(from: device.lastSeen)
            ]
            // Only a device with several interfaces lists them, so a device of one row exports as before.
            if device.isGroup {
                item["interfaces"] = device.members.map { member in
                    [
                        "id": member.id.uuidString,
                        "ipAddress": member.ipAddress,
                        "macAddress": member.macAddress,
                        "status": member.status.rawValue,
                        "lastSeen": formatter.string(from: member.lastSeen)
                    ]
                }
            }
            return item
        }
        return try? JSONSerialization.data(withJSONObject: items, options: [.prettyPrinted, .sortedKeys])
    }

    // MARK: - Helpers

    static func csvEscape(_ value: String) -> String {
        DeviceExport.csvEscape(value)
    }

    static func writeToTempFile(data: Data, name: String, ext: String) -> URL? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(name).\(ext)")
        do {
            try data.write(to: url)
            return url
        } catch {
            let error = error as NSError
            logger.error("Failed to write export file (\(error.domain, privacy: .public) \(error.code))")
            return nil
        }
    }
}
