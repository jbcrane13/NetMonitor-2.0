import Darwin
import Foundation
import Testing
@testable import NetMonitor_macOS

// MARK: - #548: the quick scan's probe tells refused from no answer

@Suite("DeviceDiscoveryCoordinator.probePort (#548)", .serialized)
struct PortProbeTests {
    @Test func aListeningPortIsOpen() async throws {
        let listener = try LoopbackSocket(listening: true)
        defer { listener.close() }
        #expect(await DeviceDiscoveryCoordinator.probePort(host: "127.0.0.1", port: listener.port, timeoutMs: 1000) == .open)
    }

    @Test func aClosedPortOnAnAnsweringHostIsRefused() async throws {
        // Bound and closed again: nothing listens there, so the host resets the connection.
        let socket = try LoopbackSocket(listening: false)
        socket.close()
        #expect(await DeviceDiscoveryCoordinator.probePort(host: "127.0.0.1", port: socket.port, timeoutMs: 1000) == .refused)
    }

    @Test func aHostThatNeverAnswersIsNoAnswer() async {
        // TEST-NET-1 (RFC 5737) is never routed: the probe times out or the host is unreachable.
        #expect(await DeviceDiscoveryCoordinator.probePort(host: "192.0.2.1", port: 23, timeoutMs: 300) == .noAnswer)
    }
}

/// A TCP socket bound to an ephemeral port on 127.0.0.1.
private struct LoopbackSocket {
    let descriptor: Int32
    let port: Int

    init(listening: Bool) throws {
        descriptor = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        try #require(descriptor >= 0 && bound)
        if listening {
            try #require(listen(descriptor, 4) == 0)
        }
        port = Int(UInt16(bigEndian: address.sin_port))
    }

    func close() {
        Darwin.close(descriptor)
    }
}
