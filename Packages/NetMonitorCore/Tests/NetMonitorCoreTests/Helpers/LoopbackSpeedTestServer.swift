import Foundation
import Network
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
    private let status: Int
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
                case .ready, .failed, .cancelled:
                    if ready.fire() { continuation.resume() }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        guard listener.port != nil else {
            listener.cancel()
            throw URLError(.cannotConnectToHost)
        }
    }

    deinit {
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

    func stop() {
        listener.cancel()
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
    /// Runs every phase against `stub` with 0.1 s download and upload phases, so no request
    /// leaves this host; the injected session still answers the latency probes.
    func useLoopback(_ stub: LoopbackSpeedTestServer) {
        selectedServer = stub.server
        duration = 0.1
    }
}

extension LoopbackSpeedTestServer {
    /// Whether a download or upload request reached the stub.
    var sawTransfer: Bool {
        requests.contains { $0.hasPrefix("GET /__down") || $0.hasPrefix("POST /__up") }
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
