import Testing
@testable import NetMonitorCore

/// #722: when two readings of the network prove it the same, prove it another, or prove nothing.
struct NetworkEvidenceTests {
    private let home = NetworkEvidence(addresses: "192.168.1.20/255.255.255.0", routedGateway: "192.168.1.1")

    @Test func everythingReadableAndEqualIsTheSameNetwork() {
        #expect(home.compared(to: NetworkEvidence(addresses: "192.168.1.20/255.255.255.0", routedGateway: "192.168.1.1")) == .same)
    }

    @Test func aDifferentGatewayBehindTheSameAddressesIsAnotherNetwork() {
        #expect(home.compared(to: NetworkEvidence(addresses: "192.168.1.20/255.255.255.0", routedGateway: "192.168.1.254")) == .different)
    }

    /// What can be read is compared even when the rest cannot: with the addresses unreadable
    /// both times, a gateway that changed is still another network.
    @Test func aGatewayThatChangedIsAnotherNetworkEvenWithUnreadableAddresses() {
        let before = NetworkEvidence(addresses: nil, routedGateway: "192.168.1.1")
        let after = NetworkEvidence(addresses: nil, routedGateway: "192.168.1.254")
        #expect(before.compared(to: after) == .different)
        #expect(home.compared(to: after) == .different)
        #expect(after.compared(to: home) == .different)
    }

    @Test func addressesThatChangedAreAnotherNetworkEvenWithAnUnreadableGateway() {
        let before = NetworkEvidence(addresses: "192.168.1.20/255.255.255.0", routedGateway: nil)
        let after = NetworkEvidence(addresses: "10.0.0.20/255.255.255.0", routedGateway: nil)
        #expect(before.compared(to: after) == .different)
        #expect(home.compared(to: after) == .different)
    }

    /// A matching part is not proof: the unreadable part may have changed.
    @Test(arguments: [
        NetworkEvidence(addresses: nil, routedGateway: "192.168.1.1"),
        NetworkEvidence(addresses: "192.168.1.20/255.255.255.0", routedGateway: nil),
        NetworkEvidence.unreadable
    ])
    func whatCouldNotAllBeReadProvesNothingWhenTheRestMatches(_ partial: NetworkEvidence) {
        #expect(home.compared(to: partial) == .unknown)
        #expect(partial.compared(to: home) == .unknown)
        #expect(partial.compared(to: partial) == .unknown)
    }

    @Test func filledTakesOnlyWhatItCouldNotRead() {
        let partial = NetworkEvidence(addresses: nil, routedGateway: "192.168.1.254")
        #expect(partial.filled(from: home) == NetworkEvidence(addresses: "192.168.1.20/255.255.255.0", routedGateway: "192.168.1.254"))
        #expect(NetworkEvidence.unreadable.filled(from: home) == home)
        #expect(home.filled(from: partial) == home)
    }

    @Test(arguments: [
        NetworkEvidence(addresses: "192.168.1.20/255.255.255.0", routedGateway: "192.168.1.1"),
        NetworkEvidence(addresses: nil, routedGateway: "192.168.1.1"),
        NetworkEvidence(addresses: "192.168.1.20/255.255.255.0", routedGateway: nil)
    ])
    func theStoredFormKeepsEachPart(_ evidence: NetworkEvidence) {
        #expect(NetworkEvidence(saved: evidence.saved) == evidence)
    }

    @Test func nothingReadableIsStoredAsNothing() {
        #expect(NetworkEvidence.unreadable.saved == nil)
        #expect(NetworkEvidence(saved: nil) == .unreadable)
        #expect(NetworkEvidence(saved: "not a stored network") == .unreadable)
    }

    /// The form rounds 7 and 8 stored reads as the same two parts.
    @Test func theEarlierStoredFormStillReads() {
        #expect(NetworkEvidence(saved: "192.168.1.20/255.255.255.0 via 192.168.1.1") == home)
    }
}
