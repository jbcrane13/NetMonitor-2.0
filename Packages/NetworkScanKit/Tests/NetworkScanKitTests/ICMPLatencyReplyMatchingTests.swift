import Testing
@testable import NetworkScanKit

/// #724: the scan's ICMP sweep takes a reply for a probe only when the probed address sent it.
/// The kernel can deliver another socket's echo reply to this one (#435), so the sequence number
/// alone does not say whose reply it is.
struct ICMPLatencyReplyMatchingTests {
    private let sent = ContinuousClock.now

    private func pending() -> [UInt16: ICMPLatencyPhase.PendingProbe] {
        [1: (ip: "192.168.1.10", sendTime: sent), 2: (ip: "192.168.1.11", sendTime: sent)]
    }

    /// An ICMP message behind a 20-byte IPv4 header, as the socket returns it.
    private func packet(type: UInt8 = 0, sequence: UInt16) -> ArraySlice<UInt8> {
        var buf = [UInt8](repeating: 0, count: 28)
        buf[0] = 0x45
        buf[20] = type
        buf[26] = UInt8(sequence >> 8)
        buf[27] = UInt8(sequence & 0xFF)
        return buf[...]
    }

    @Test("A reply from the probed address with its sequence number is that probe's")
    func replyFromTheProbedAddressMatches() {
        var probes = pending()
        let probe = ICMPLatencyPhase.takeProbe(answeredBy: packet(sequence: 1), from: "192.168.1.10", pending: &probes)
        #expect(probe?.ip == "192.168.1.10")
        #expect(probes.keys.sorted() == [2])
    }

    @Test("A reply with a matching sequence number from another address sets no device's latency")
    func replyFromAnotherAddressIsIgnored() {
        var probes = pending()
        let probe = ICMPLatencyPhase.takeProbe(answeredBy: packet(sequence: 1), from: "8.8.8.8", pending: &probes)
        #expect(probe == nil)
        // The probe is still waiting, so the device's own reply is matched when it arrives.
        #expect(probes.keys.sorted() == [1, 2])
        let own = ICMPLatencyPhase.takeProbe(answeredBy: packet(sequence: 1), from: "192.168.1.10", pending: &probes)
        #expect(own?.ip == "192.168.1.10")
    }

    @Test("One scanned device's reply is not taken for another's probe")
    func replyFromAnotherScannedDeviceIsIgnored() {
        var probes = pending()
        let probe = ICMPLatencyPhase.takeProbe(answeredBy: packet(sequence: 1), from: "192.168.1.11", pending: &probes)
        #expect(probe == nil)
        #expect(probes.keys.sorted() == [1, 2])
    }

    @Test("A reply whose sender is unknown is ignored")
    func replyWithNoSenderIsIgnored() {
        var probes = pending()
        #expect(ICMPLatencyPhase.takeProbe(answeredBy: packet(sequence: 1), from: nil, pending: &probes) == nil)
        #expect(probes.count == 2)
    }

    @Test("A reply without an IP header is matched the same way")
    func replyWithoutIPHeaderMatches() {
        var probes = pending()
        let bare: [UInt8] = [0, 0, 0, 0, 0, 0, 0, 2]
        let probe = ICMPLatencyPhase.takeProbe(answeredBy: bare[...], from: "192.168.1.11", pending: &probes)
        #expect(probe?.ip == "192.168.1.11")
    }

    @Test("Anything but an echo reply, an unsent sequence number or a short packet matches nothing")
    func otherPacketsMatchNothing() {
        var probes = pending()
        #expect(ICMPLatencyPhase.takeProbe(answeredBy: packet(type: 8, sequence: 1), from: "192.168.1.10", pending: &probes) == nil)
        #expect(ICMPLatencyPhase.takeProbe(answeredBy: packet(sequence: 9), from: "192.168.1.10", pending: &probes) == nil)
        #expect(ICMPLatencyPhase.takeProbe(answeredBy: packet(sequence: 1).prefix(24), from: "192.168.1.10", pending: &probes) == nil)
        #expect(probes.count == 2)
    }
}
