import Foundation
import NetMonitorCore
import SwiftData

/// Writes what "Clear All Data" says it deletes to one CSV file (#948): devices, targets and
/// measurements, each block with its own header line.
enum DataExporter {
    /// Measurements are read one window at a time, so memory doesn't grow with the history.
    static let window: TimeInterval = 6 * 60 * 60
    /// A window bounds time, not rows: many targets at short intervals fill one past the memory limit.
    static let batchSize = 10_000

    /// Puts the finished file at `destination`; a failure leaves what was there alone.
    @concurrent
    static func export(_ container: ModelContainer, to destination: URL) async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "netmonitor-export-\(UUID()).csv")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data().write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try writeDevicesAndTargets(from: ModelContext(container), to: handle)
        try writeMeasurements(from: container, to: handle)
        try Data(contentsOf: file, options: .mappedIfSafe).write(to: destination, options: .atomic)
    }

    private static func writeDevicesAndTargets(from context: ModelContext, to handle: FileHandle) throws {
        let devices = try DeviceGroups.project(context.fetch(FetchDescriptor<LocalDevice>(sortBy: [SortDescriptor(\.firstSeen)])))
        guard let rows = DeviceExport.csv(devices, includingNotes: true) else { throw CocoaError(.fileWriteUnknown) }
        try handle.write(contentsOf: rows)
        let formatter = ISO8601DateFormatter()
        var csv = "\nid,name,host,port,protocol,checkInterval,timeout,isEnabled,createdAt\n"
        for target in try context.fetch(FetchDescriptor<NetworkTarget>(sortBy: [SortDescriptor(\.createdAt)])) {
            csv += "\(target.id),\(DeviceExport.csvEscape(target.name)),\(DeviceExport.csvEscape(target.host)),"
            csv += "\(target.port.map { String($0) } ?? ""),\(DeviceExport.csvEscape(target.targetProtocol.rawValue)),"
            csv += "\(target.checkInterval),\(target.timeout),\(target.isEnabled),\(formatter.string(from: target.createdAt))\n"
        }
        try handle.write(contentsOf: Data(csv.utf8))
    }

    private static func writeMeasurements(from container: ModelContainer, to handle: FileHandle) throws {
        try handle.write(contentsOf: Data("\ntargetID,targetName,timestamp,latencyMs,isReachable,errorMessage\n".utf8))
        let formatter = ISO8601DateFormatter()
        var next = try firstTimestamp(from: .distantPast, in: ModelContext(container))
        while let start = next {
            let end = start.addingTimeInterval(window)
            var from = start
            var ties = 0
            var more = true
            while more {
                try autoreleasepool {
                    // Each batch starts at the last timestamp written, so a row deleted before it shifts nothing.
                    // The ID breaks ties between equal timestamps, so no row is skipped or repeated between batches.
                    let cursor = from
                    var rows = FetchDescriptor<TargetMeasurement>(
                        predicate: #Predicate { $0.timestamp >= cursor && $0.timestamp < end },
                        sortBy: [SortDescriptor(\.timestamp), SortDescriptor(\.id)]
                    )
                    rows.fetchLimit = batchSize
                    rows.fetchOffset = ties
                    rows.relationshipKeyPathsForPrefetching = [\.target]
                    let context = ModelContext(container)
                    let batch = try context.fetch(rows)
                    var csv = ""
                    for row in batch {
                        csv += "\(row.target?.id.uuidString ?? ""),\(DeviceExport.csvEscape(row.target?.name ?? "")),"
                        csv += "\(formatter.string(from: row.timestamp)),\(row.latency.map { String($0) } ?? ""),"
                        csv += "\(row.isReachable),\(DeviceExport.csvEscape(row.errorMessage ?? ""))\n"
                    }
                    try handle.write(contentsOf: Data(csv.utf8))
                    if let last = batch.last?.timestamp {
                        let same = batch.count { $0.timestamp == last }
                        ties = last == cursor ? ties + same : same
                        from = last
                    }
                    more = batch.count == batchSize
                    withExtendedLifetime(context) {}
                }
            }
            next = try firstTimestamp(from: end, in: ModelContext(container))
        }
    }

    /// The earliest saved timestamp at or after `date`, so a gap costs one read.
    private static func firstTimestamp(from date: Date, in context: ModelContext) throws -> Date? {
        var first = FetchDescriptor<TargetMeasurement>(predicate: #Predicate { $0.timestamp >= date }, sortBy: [SortDescriptor(\.timestamp)])
        first.fetchLimit = 1
        return try context.fetch(first).first?.timestamp
    }
}

/// Outlives the Data page, which is rebuilt on every Settings tab change: Clear stays off until the
/// export ends, and a failure shows when the page is back.
@MainActor
@Observable
final class DataExportStatus {
    static let shared = DataExportStatus()
    var isRunning = false
    var failed = false
}
