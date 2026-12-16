import Testing
@testable import NetMonitorCore

/// #724: a Ping row shows the TTL its reply arrived with, not a fixed 64.
struct PingResultTTLTests {
    private func row(_ kind: ICMPResponse.Kind, ttl: Int?) -> PingResult {
        PingService.pingResult(
            sequence: 3, host: "nas.local", ip: "192.168.1.20",
            response: ICMPResponse(kind: kind, sourceIP: "192.168.1.20", rtt: 2.5, ttl: ttl)
        )
    }

    @Test("An echo reply's row carries the reply's TTL", arguments: [128, 255, 64])
    func replyRowCarriesItsTTL(ttl: Int) {
        let result = row(.echoReply(sequence: 9), ttl: ttl)
        #expect(result.ttl == ttl)
        #expect(!result.isTimeout)
        #expect(result.sequence == 3)
        #expect(result.host == "nas.local")
        #expect(result.ipAddress == "192.168.1.20")
        #expect(result.time == 2.5)
        #expect(result.method == .icmp)
    }

    @Test("A reply with no IP header has no TTL to show")
    func replyWithoutTTLShowsNone() {
        #expect(row(.echoReply(sequence: 9), ttl: nil).ttl == nil)
    }

    @Test("A timeout has no TTL")
    func timeoutHasNoTTL() {
        let result = row(.timeout, ttl: nil)
        #expect(result.isTimeout)
        #expect(result.ttl == nil)
    }

    /// A router's Time Exceeded has its own IP header and TTL, which is not the target's.
    @Test("A response that is not an echo reply has no TTL, whatever its own header says")
    func nonReplyHasNoTTL() {
        let result = row(.timeExceeded(routerIP: "10.0.0.1", originalSequence: 9), ttl: 250)
        #expect(result.isTimeout)
        #expect(result.ttl == nil)
    }
}
