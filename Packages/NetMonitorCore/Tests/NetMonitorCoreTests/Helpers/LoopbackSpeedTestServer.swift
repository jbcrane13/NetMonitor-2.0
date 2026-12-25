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
/// the download phase's refusal path (429). Only with `downloadBytes` does it move real data, for a
/// test that checks the measured speeds.
final class LoopbackSpeedTestServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "LoopbackSpeedTestServer")
    /// The status every request gets.
    let status: Int
    /// False: requests are recorded but never answered (see `init`).
    let isAnswering: Bool
    /// The size of each download's body; 0 answers everything with an empty body (see `init`).
    let downloadBytes: Int
    private let lock = NSLock()
    private var requestLines: [String] = [] // guarded by `lock`
    private var finishedUploads = 0 // guarded by `lock`

    /// Starts listening on 127.0.0.1 at a free port, answering every request with `status`.
    ///
    /// With `isAnswering: false` the stub records each request and reads it to the end but never
    /// answers it, so each download or upload stream makes one request per phase rather than a new
    /// one each time the last completes. A test that only checks that requests arrived can then use
    /// a long transfer window without opening thousands of loopback connections.
    ///
    /// With `downloadBytes` the stub moves real data: a download gets a body of that size, and an
    /// upload is answered only once its whole body has been read. Each connection carries one
    /// transfer; the stub leaves the next request on it unanswered, so a long window adds no load.
    init(status: Int = 200, isAnswering: Bool = true, downloadBytes: Int = 0) async throws {
        self.status = status
        self.isAnswering = isAnswering
        self.downloadBytes = downloadBytes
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

    /// The request lines received so far, such as `GET /__down HTTP/1.1`.
    var requests: [String] {
        lock.withLock { requestLines }
    }

    /// Uploads whose whole body was read. Counted only with `downloadBytes`.
    var completedUploads: Int {
        lock.withLock { finishedUploads }
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveHead(connection, buffer: Data())
    }

    /// Reads until the end of the request head, answers, then closes: an upload body is not read.
    /// A stub that doesn't answer reads on until the client closes instead, and one with
    /// `downloadBytes` carries out the transfer.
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
                guard isAnswering else {
                    Self.discardUntilClosed(connection)
                    return
                }
                guard downloadBytes == 0 else {
                    transfer(connection, head: text, bodyRead: head.distance(from: end.upperBound, to: head.endIndex))
                    return
                }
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

    /// Sends a download's body, or reads the rest of an upload's.
    private func transfer(_ connection: NWConnection, head: String, bodyRead: Int) {
        if head.hasPrefix("GET ") {
            finish(connection, body: Data(count: downloadBytes))
            return
        }
        let lengthHeader = head.lowercased().components(separatedBy: "\r\n").first { $0.hasPrefix("content-length:") }
        guard let length = lengthHeader?.split(separator: ":").last.flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }) else {
            connection.cancel()
            return
        }
        readUpload(connection, remaining: length - bodyRead)
    }

    private func readUpload(_ connection: NWConnection, remaining: Int) {
        guard remaining > 0 else {
            lock.withLock { finishedUploads += 1 }
            finish(connection, body: Data())
            return
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, _, _ in
            guard let self, let data else {
                connection.cancel()
                return
            }
            readUpload(connection, remaining: remaining - data.count)
        }
    }

    /// Answers a transfer and keeps the connection open, so the client has no reason to open another.
    private func finish(_ connection: NWConnection, body: Data) {
        let head = "HTTP/1.1 \(status) Stub\r\nContent-Length: \(body.count)\r\n\r\n"
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in
            Self.discardUntilClosed(connection)
        })
    }

    /// Reads and drops whatever arrives (an upload body) until the client closes the connection.
    private static func discardUntilClosed(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { _, _, isComplete, error in
            if isComplete || error != nil {
                connection.cancel()
            } else {
                discardUntilClosed(connection)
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
    /// answers the latency probes.
    ///
    /// Download and upload are timed phases: each ends `transferWindow` seconds after it starts
    /// (rounded up to the service's 200 ms sampling step), whatever has arrived by then.
    /// - Against an answering stub the default is 0.1 s. That's enough for a run that only has to
    ///   finish; a test that asserts a request *reached* the stub passes `requestWindow`, with a stub
    ///   that doesn't answer (`isAnswering: false`), so the long window adds no connections.
    /// - Against a refusing stub the default is `requestWindow`, so the refusal is counted before
    ///   the download phase ends: the phase throws only for a refusal it has counted by then.
    /// Under heavy CPU contention a loopback request took up to a few hundred milliseconds to arrive,
    /// so `requestWindow` keeps several times that. A tighter guarantee would need a production
    /// seam for the phase clock.
    func useLoopback(_ stub: LoopbackSpeedTestServer, transferWindow: TimeInterval? = nil) {
        selectedServer = stub.server
        duration = transferWindow ?? (Self.isMeasurableResponse(statusCode: stub.status) ? 0.1 : Self.requestWindow)
    }

    /// A transfer phase long enough for its first request to reach a loopback stub and be answered.
    static let requestWindow: TimeInterval = 2.0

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
