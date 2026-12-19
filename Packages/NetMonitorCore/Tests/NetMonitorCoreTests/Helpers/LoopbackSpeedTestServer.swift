import Foundation
import Network
import Testing
@testable import NetMonitorCore

/// A speed-test server on this host's loopback interface, for `SpeedTestService` tests.
///
/// `SpeedTestService` measures latency through its injected session, but download and upload
/// build their own sessions, so a mocked session alone still sends those phases to Cloudflare.
/// Pointing `selectedServer` at this stub keeps a whole run on 127.0.0.1: every request gets the
/// same status with an empty body, and the stub records each request line it answers.
/// Seam note: it catches a run that leaves loopback (the request never arrives here) and drives
/// the download phase's refusal path (429); it doesn't measure real throughput.
final class LoopbackSpeedTestServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "LoopbackSpeedTestServer")
    /// The status every request gets.
    let status: Int
    private let lock = NSLock()
    private var requestLines: [String] = [] // guarded by `lock`

    /// Starts listening on 127.0.0.1 at a free port, answering every request with `status`.
    init(status: Int = 200) async throws {
        self.status = status
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        parameters.allowLocalEndpointReuse = true
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            self?.serve(connection)
        }
        let ready = OneShot()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready, .waiting, .failed, .cancelled:
                    if ready.fire() { continuation.resume() }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        // `.waiting` (can't bind yet) or a failure ends the setup too, rather than hanging the test.
        guard case .ready = listener.state, listener.port != nil else {
            listener.cancel()
            throw URLError(.cannotConnectToHost)
        }
    }

    deinit {
        listener.cancel()
    }

    /// Stops listening. Call it in a `defer` right after creating the stub: `useLoopback(_:)`
    /// copies only the stub's URLs, so without a later use Swift may release the stub, and close
    /// its listener, before the run that needs it has finished.
    func stop() {
        listener.cancel()
    }

    /// The port the stub listens on.
    var port: UInt16 {
        listener.port?.rawValue ?? 0
    }

    /// Latency, download and upload URLs on this stub.
    var server: SpeedTestServer {
        SpeedTestServer(
            id: "test-loopback-\(port)",
            name: "Loopback (test)",
            location: "This host",
            downloadURL: "http://127.0.0.1:\(port)/__down",
            uploadURL: "http://127.0.0.1:\(port)/__up",
            pingURL: "http://127.0.0.1:\(port)/"
        )
    }

    /// The request lines answered so far, such as `GET /__down HTTP/1.1`.
    var requests: [String] {
        lock.withLock { requestLines }
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveHead(connection, buffer: Data())
    }

    /// Reads until the end of the request head, answers, then closes: an upload body is not read.
    private func receiveHead(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            var head = buffer
            if let data { head.append(data) }
            if let end = head.range(of: Data("\r\n\r\n".utf8)) {
                let text = String(bytes: head[head.startIndex..<end.lowerBound], encoding: .utf8) ?? ""
                let line = text.components(separatedBy: "\r\n").first ?? ""
                lock.withLock { requestLines.append(line) }
                let response = "HTTP/1.1 \(status) Stub\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                    connection.cancel()
                })
            } else if isComplete || error != nil {
                connection.cancel()
            } else {
                receiveHead(connection, buffer: head)
            }
        }
    }
}

/// True the first time `fire()` is called, false after.
private final class OneShot: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    func fire() -> Bool {
        lock.withLock {
            defer { fired = true }
            return !fired
        }
    }
}

/// Requests a mocked session answered, for checking that a test's stub was really used.
final class RequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []

    var count: Int {
        lock.withLock { urls.count }
    }

    var all: [URL] {
        lock.withLock { urls }
    }

    func record(_ request: URLRequest) {
        guard let url = request.url else { return }
        lock.withLock { urls.append(url) }
    }
}

@MainActor
extension SpeedTestService {
    /// Runs every phase against `stub`, so no request leaves this host; the injected session still
    /// answers the latency probes. Download and upload get 0.1 s phases, or 1 s against a refusing
    /// stub, so its refusal lands well before the download phase ends: the phase throws only for a
    /// refusal it has counted by then.
    func useLoopback(_ stub: LoopbackSpeedTestServer) {
        selectedServer = stub.server
        duration = Self.isMeasurableResponse(statusCode: stub.status) ? 0.1 : 1.0
    }

    /// Waits until a started run has left `.idle`, so a stop made after it lands in a run that is
    /// under way rather than in `startTest()`'s set-up (see SpeedTestStopSettlesTests). If the run
    /// hasn't started within `timeout`, records an issue at the caller, so the test fails on the
    /// missed precondition rather than only on the assertions that depend on it.
    @discardableResult
    func waitUntilRunStarted(
        timeout: Duration = .seconds(5),
        sourceLocation: SourceLocation = #_sourceLocation
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while phase == .idle, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        guard phase != .idle else {
            Issue.record("the run had not left .idle after \(timeout)", sourceLocation: sourceLocation)
            return false
        }
        return true
    }
}

extension LoopbackSpeedTestServer {
    /// Whether a download request reached the stub.
    var sawDownload: Bool {
        requests.contains { $0.hasPrefix("GET /__down") }
    }

    /// Whether an upload request reached the stub.
    var sawUpload: Bool {
        requests.contains { $0.hasPrefix("POST /__up") }
    }
}

extension SpeedTestServer {
    /// Latency, download and upload URLs on the loopback discard port: a run that gets past
    /// `stopTest()` fails on this host instead of reaching the default Cloudflare server.
    static let offlineLoopback = SpeedTestServer(
        id: "test-loopback",
        name: "Loopback (test)",
        location: "This host",
        downloadURL: "http://127.0.0.1:9/__down",
        uploadURL: "http://127.0.0.1:9/__up",
        pingURL: "http://127.0.0.1:9/"
    )
}
