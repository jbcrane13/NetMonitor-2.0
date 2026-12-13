import Testing
import Foundation
import Network
@testable import NetworkScanKit

/// Loopback only: every connection here goes to 127.0.0.1, so nothing leaves the machine.
@Suite("TCPProbeScanPhase refused port (#727)")
struct TCPProbeRefusedPortTests {

    @Test("a closed port that answers with a reset is reported as refused, not as a timeout")
    func closedPortIsRefused() async throws {
        let port = try LoopbackSocket.closedPort()

        let outcome = await TCPProbeScanPhase.probePort(
            ip: "127.0.0.1",
            port: port,
            timeout: .seconds(1),
            requiredInterfaceType: nil
        )

        guard case .refused = outcome else {
            Issue.record("expected .refused, got \(outcome)")
            return
        }
    }

    @Test("an open port completes the handshake and is reported as reachable")
    func openPortIsReachable() async throws {
        let socket = try LoopbackSocket()
        defer { socket.close() }

        let outcome = await TCPProbeScanPhase.probePort(
            ip: "127.0.0.1",
            port: socket.port,
            timeout: .seconds(1),
            requiredInterfaceType: nil
        )

        guard case .reachable = outcome else {
            Issue.record("expected .reachable, got \(outcome)")
            return
        }
    }
}

// MARK: - Test helpers

/// A TCP socket listening on a free 127.0.0.1 port. The kernel completes the handshake
/// without an `accept`.
private struct LoopbackSocket {
    struct SetupError: Error {
        let step: String
        let code: Int32
    }

    let descriptor: Int32
    let port: UInt16

    /// A 127.0.0.1 port with nothing on it: the port of a listener that was just closed, so
    /// the kernel answers a connect with a reset. (A socket that is bound but not listening
    /// gets no reset on macOS, so holding the port open isn't an option.)
    static func closedPort() throws -> UInt16 {
        let socket = try LoopbackSocket()
        socket.close()
        return socket.port
    }

    init() throws {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw SetupError(step: "socket", code: errno) }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)

        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(descriptor, $0, length) }
        }
        guard bound == 0 else {
            let code = errno
            Darwin.close(descriptor)
            throw SetupError(step: "bind", code: code)
        }

        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        guard named == 0 else {
            let code = errno
            Darwin.close(descriptor)
            throw SetupError(step: "getsockname", code: code)
        }

        guard Darwin.listen(descriptor, 4) == 0 else {
            let code = errno
            Darwin.close(descriptor)
            throw SetupError(step: "listen", code: code)
        }

        self.descriptor = descriptor
        port = UInt16(bigEndian: address.sin_port)
    }

    func close() {
        Darwin.close(descriptor)
    }
}
