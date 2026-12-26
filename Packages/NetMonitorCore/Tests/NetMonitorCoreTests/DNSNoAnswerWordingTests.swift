import dnssd
import Testing
@testable import NetMonitorCore

@Suite("DNS system resolver wording")
struct DNSNoAnswerWordingTests {
    /// The system resolver reports a failed server and an empty name the same way (#884).
    @Test func noSuchRecordDoesNotClaimTheNameHasNone() {
        let error = DNSError.map(errorCode: DNSServiceErrorType(kDNSServiceErr_NoSuchRecord), domain: "example.com", type: .a)

        #expect(error.errorDescription == "No A records returned for example.com. The name may not exist, or the DNS server failed.")
    }
}
