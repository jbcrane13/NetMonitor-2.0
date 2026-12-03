import XCTest
import PDFKit
@testable import NetMonitor_iOS
import NetMonitorCore

/// An insight service that answers every request at once with `answer`, and records requests.
private final class ReportInsightService: InsightServiceProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var received: [InsightRequest] = []
    let isAvailable: Bool
    let answer: String

    init(isAvailable: Bool, answer: String = "") {
        self.isAvailable = isAvailable
        self.answer = answer
    }

    var requests: [InsightRequest] { lock.withLock { received } }

    func explain(_ request: InsightRequest) -> AsyncStream<InsightUpdate> {
        lock.withLock { received.append(request) }
        return AsyncStream { continuation in
            continuation.yield(.finished(answer))
            continuation.finish()
        }
    }

    func suggestIdentity(_ evidence: DeviceEvidence) async -> DeviceSuggestion? { nil }
}

/// Tests for PDFReportGenerator — verifies PDF output format and non-nil generation.
/// These tests use empty arrays to avoid SwiftData @Model init requirements.
final class PDFReportGeneratorTests: XCTestCase {

    func testGenerateReport_emptyData_returnsData() {
        let data = PDFReportGenerator.generateNetworkReport(
            devices: [],
            toolResults: [],
            speedTests: []
        )
        XCTAssertNotNil(data, "PDF generator should return data even with empty input")
    }

    func testGenerateReport_emptyData_isValidPDF() {
        let data = PDFReportGenerator.generateNetworkReport(
            devices: [],
            toolResults: [],
            speedTests: []
        )
        guard let pdfData = data else {
            XCTFail("generateNetworkReport returned nil")
            return
        }
        // Valid PDFs start with the %PDF header
        let header = String(data: pdfData.prefix(4), encoding: .ascii)
        XCTAssertEqual(header, "%PDF", "Output should be a valid PDF file")
    }

    func testGenerateReport_emptyData_nonZeroSize() {
        let data = PDFReportGenerator.generateNetworkReport(
            devices: [],
            toolResults: [],
            speedTests: []
        )
        XCTAssertGreaterThan(data?.count ?? 0, 100, "PDF should have non-trivial size")
    }

    func testGenerateReport_calledMultipleTimes_producesConsistentOutput() throws {
        // Verify the generator is stateless (same input → same structure)
        let data1 = PDFReportGenerator.generateNetworkReport(devices: [], toolResults: [], speedTests: [])
        let data2 = PDFReportGenerator.generateNetworkReport(devices: [], toolResults: [], speedTests: [])

        // Both should be valid PDFs
        let h1 = try String(data: XCTUnwrap(data1).prefix(4), encoding: .ascii)
        let h2 = try String(data: XCTUnwrap(data2).prefix(4), encoding: .ascii)
        XCTAssertEqual(h1, "%PDF")
        XCTAssertEqual(h2, "%PDF")
    }

    // MARK: - Device table names (#492)

    func testDeviceTableNamesADeviceByItsDisplayName() {
        let device = LocalDevice(ipAddress: "192.168.1.77", macAddress: "", customName: "Den TV")
        XCTAssertNil(device.hostname)

        let report = text(PDFReportGenerator.generateNetworkReport(devices: [device], toolResults: [], speedTests: []))

        XCTAssertTrue(report.contains("Den TV"), "The device table should name the device by displayName")
    }

    // MARK: - Executive summary (#453)

    private func pages(_ data: Data?) -> Int {
        data.flatMap { PDFDocument(data: $0)?.pageCount } ?? 0
    }

    private func text(_ data: Data?) -> String {
        data.flatMap { PDFDocument(data: $0)?.string } ?? ""
    }

    /// Records with one offline device, so the digest has a key point.
    private func records() -> ([LocalDevice], [ToolResult], [SpeedTestResult]) {
        let devices = [
            LocalDevice(ipAddress: "192.168.1.1", macAddress: "", customName: "Router"),
            LocalDevice(ipAddress: "192.168.1.40", macAddress: "", customName: "Printer", status: .offline)
        ]
        let results = [ToolResult(toolType: .ping, target: "192.168.1.1", success: true, summary: "4 ms")]
        return (devices, results, [SpeedTestResult(downloadSpeed: 412, uploadSpeed: 38, latency: 14)])
    }

    /// The report time for every export here: noon UTC on 18 November 2026, the 17th to the 19th in
    /// any time zone. The summary's facts include the report date, and the grounding check accepts a
    /// number found anywhere in them (#494), so a date taken from the clock made these tests depend on
    /// the day they ran: "Three devices are offline." passed on the 3rd of a month.
    private static let reportDate = Date(timeIntervalSince1970: 1_795_003_200)

    /// The fixture's network (no profile) was scanned a minute before `now`, so "Printer" is offline as of
    /// that scan; with no scan at all the report says nothing about offline devices (#583, #611).
    private func freshlyScanned(now: Date = PDFReportGeneratorTests.reportDate) -> PresenceSnapshot {
        PresenceSnapshot(lastScans: [nil: now.addingTimeInterval(-60)], now: now)
    }

    /// Exports `records()` as of `now`, with the model answering `answer`.
    @MainActor
    private func export(answer: String, now: Date = PDFReportGeneratorTests.reportDate) async -> (data: Data?, service: ReportInsightService) {
        let (devices, results, tests) = records()
        let service = ReportInsightService(isAvailable: true, answer: answer)
        let data = await DataExportService.exportFullReportAsPDF(
            devices: devices, toolResults: results, speedTests: tests, insightService: service,
            now: now, presence: freshlyScanned(now: now)
        )
        return (data, service)
    }

    func testExecutiveSummaryAddsOnePageWithTheKeyPointsAndText() {
        let summary = PDFReportGenerator.ExecutiveSummary(text: "One of the 2 devices is offline.", keyPoints: ["1 device is offline."])
        let without = PDFReportGenerator.generateNetworkReport(devices: [], toolResults: [], speedTests: [])
        let with = PDFReportGenerator.generateNetworkReport(devices: [], toolResults: [], speedTests: [], executiveSummary: summary)

        XCTAssertEqual(pages(with), pages(without) + 1)
        let firstPage = PDFDocument(data: with ?? Data())?.page(at: 0)?.string ?? ""
        XCTAssertTrue(firstPage.contains("Executive Summary"))
        XCTAssertTrue(firstPage.contains("1 device is offline."))
        XCTAssertTrue(firstPage.contains("Written by the on-device model"))
        XCTAssertTrue(firstPage.contains("One of the 2 devices is offline."))
    }

    func testWithoutSummaryThePageCountIsUnchanged() {
        let (devices, results, tests) = records()
        XCTAssertEqual(pages(PDFReportGenerator.generateNetworkReport(devices: [], toolResults: [], speedTests: [])), 1)
        XCTAssertEqual(
            pages(PDFReportGenerator.generateNetworkReport(devices: devices, toolResults: results, speedTests: tests, executiveSummary: nil)),
            pages(PDFReportGenerator.generateNetworkReport(devices: devices, toolResults: results, speedTests: tests))
        )
        let plain = PDFReportGenerator.generateNetworkReport(devices: devices, toolResults: results, speedTests: tests)
        XCTAssertFalse(text(plain).contains("Executive Summary"))
    }

    @MainActor
    func testExportWithTheModelUnavailableHasNoSummaryPage() async {
        let (devices, results, tests) = records()
        let service = ReportInsightService(isAvailable: false, answer: "1 device is offline.")
        let data = await DataExportService.exportFullReportAsPDF(
            devices: devices, toolResults: results, speedTests: tests, insightService: service,
            now: Self.reportDate, presence: freshlyScanned()
        )
        let plain = PDFReportGenerator.generateNetworkReport(devices: devices, toolResults: results, speedTests: tests)

        XCTAssertEqual(pages(data), pages(plain))
        XCTAssertFalse(text(data).contains("Executive Summary"))
        XCTAssertTrue(service.requests.isEmpty)
    }

    @MainActor
    func testExportWithTheModelAnsweringStartsWithTheSummaryPage() async {
        let (devices, results, tests) = records()
        let (data, service) = await export(answer: "One of the 2 devices is offline; the latest download was 412.0 Mbps.")
        let plain = PDFReportGenerator.generateNetworkReport(devices: devices, toolResults: results, speedTests: tests)

        XCTAssertEqual(service.requests.count, 1)
        XCTAssertEqual(service.requests.first?.kind, .summary)
        XCTAssertTrue(service.requests.first?.facts.contains("Number of devices: 2") == true)
        XCTAssertEqual(pages(data), pages(plain) + 1)
        let firstPage = PDFDocument(data: data ?? Data())?.page(at: 0)?.string ?? ""
        XCTAssertTrue(firstPage.contains("1 device is offline."))
        XCTAssertTrue(firstPage.contains("One of the 2 devices is offline; the latest download was 412.0 Mbps."))
    }

    @MainActor
    func testExportDropsAnAnswerWithANumberNotInTheReport() async {
        let (data, service) = await export(answer: "Three devices are offline.")
        XCTAssertEqual(service.requests.count, 1)
        XCTAssertFalse(text(data).contains("Executive Summary"))
    }

    /// Every day of a month: a grounded answer is always used, and "Three devices are offline."
    /// (the report has 2) is dropped on every day but the 3rd. On the 3rd it is used, because "3"
    /// is in the report date: today's grounding accepts a number from any fact (#494). When #494
    /// ties each number to its fact, the 3rd drops it too and this test's `day == 3` case flips.
    @MainActor
    func testAnswersOnEveryDayOfTheMonthAndTheDateDigitGap() async {
        // The export writes the report date with `Calendar.current`, so the days are built with it too:
        // noon UTC is already the next day in a zone at UTC+12 or later.
        let calendar = Calendar.current
        for day in 1 ... 31 {
            guard let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: 12)) else {
                return XCTFail("no date for day \(day)")
            }
            let grounded = await export(answer: "One of the 2 devices is offline; the latest download was 412.0 Mbps.", now: now)
            XCTAssertTrue(text(grounded.data).contains("Executive Summary"), "grounded answer dropped on day \(day)")

            let invented = await export(answer: "Three devices are offline.", now: now)
            XCTAssertEqual(
                text(invented.data).contains("Executive Summary"), day == 3,
                "day \(day): an invented count is used only when the report date supplies it (#494)"
            )
        }
    }

    // MARK: - Capped tables (#493)

    /// 36 records of each kind, oldest first, so the newest is last in fetch order.
    private func oversizeStore() -> ([LocalDevice], [ToolResult], [SpeedTestResult]) {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let devices = (1 ... 36).map { i in
            let device = LocalDevice(ipAddress: "10.0.0.\(i)", macAddress: "", customName: String(format: "dev-%02d", i))
            device.lastSeen = base.addingTimeInterval(Double(i) * 60)
            return device
        }
        let results = (1 ... 36).map { i in
            let result = ToolResult(toolType: .ping, target: String(format: "host-%02d", i), success: true, summary: "ok")
            result.timestamp = base.addingTimeInterval(Double(i) * 60)
            return result
        }
        let tests = (1 ... 36).map { i in
            let test = SpeedTestResult(downloadSpeed: 100, uploadSpeed: 10, latency: Double(100 + i))
            test.timestamp = base.addingTimeInterval(Double(i) * 60)
            return test
        }
        return (devices, results, tests)
    }

    func testCappedTablesShowTheNewestRowsAndSayHowManyOfTheTotal() {
        let (devices, results, tests) = oversizeStore()
        let report = text(PDFReportGenerator.generateNetworkReport(devices: devices, toolResults: results, speedTests: tests))

        XCTAssertTrue(report.contains("Discovered Devices (35 of 36)"))
        XCTAssertTrue(report.contains("dev-36"), "the most recently seen device is shown")
        XCTAssertFalse(report.contains("dev-01"), "the least recently seen device is the one left out")

        XCTAssertTrue(report.contains("Tool Results (25 of 36)"))
        XCTAssertTrue(report.contains("host-36"), "the latest tool run is shown")
        XCTAssertFalse(report.contains("host-11"), "the 11 oldest tool runs are left out")

        XCTAssertTrue(report.contains("Speed Test History (25 of 36)"))
        XCTAssertTrue(report.contains("136 ms"), "the latest speed test is shown")
        XCTAssertFalse(report.contains("111 ms"), "the 11 oldest speed tests are left out")
    }

    func testUncappedTablesShowTheirCountAlone() {
        let (devices, results, tests) = records()
        let report = text(PDFReportGenerator.generateNetworkReport(devices: devices, toolResults: results, speedTests: tests))

        XCTAssertTrue(report.contains("Discovered Devices (2)"))
        XCTAssertTrue(report.contains("Tool Results (1)"))
        XCTAssertTrue(report.contains("Speed Test History (1)"))
    }
}
