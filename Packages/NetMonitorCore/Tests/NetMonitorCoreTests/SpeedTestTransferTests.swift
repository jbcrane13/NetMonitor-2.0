import Foundation
import Testing
@testable import NetMonitorCore

/// The speeds a whole run measures from real data, entirely on this host: `LoopbackSpeedTestServer`
/// sends download bytes and reads the uploads (#834). The other default speed tests move no data,
/// so a run that reports 0 Mbps passes them.
@MainActor
struct SpeedTestTransferTests {

    @Test("A run that moves data reports download and upload speeds above zero", .timeLimit(.minutes(1)))
    func transferredDataGivesPositiveSpeeds() async throws {
        let session = MockURLProtocol.makeSession { @Sendable request in
            // swiftlint:disable:next force_unwrapping
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data())
        }
        let stub = try await LoopbackSpeedTestServer(downloadBytes: 1_000_000)
        defer { stub.stop() }
        let service = SpeedTestService(session: session)
        service.useLoopback(stub, transferWindow: SpeedTestService.requestWindow)

        let result = try await service.startTest()

        #expect(result.downloadSpeed > 0)
        #expect(result.uploadSpeed > 0)
        #expect(service.downloadSpeed == result.downloadSpeed)
        #expect(service.uploadSpeed == result.uploadSpeed)
        #expect(service.peakDownloadSpeed > 0)
        #expect(service.peakUploadSpeed > 0)
        #expect(service.phase == .complete)
        #expect(stub.sawDownload, "the download reached the loopback stub")
        #expect(stub.completedUploads > 0, "the stub read at least one whole upload")
    }
}
