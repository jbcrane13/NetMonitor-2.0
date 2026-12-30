import Foundation
import os
import Testing
@testable import NetMonitorCore

/// A maker comes from the bundled list alone: nothing asks macvendors.com (#992).
struct MACVendorNoRequestTests {
    @Test("Unlisted public MAC has no maker and asks no one")
    func unlistedMACAsksNoOne() async {
        URLProtocol.registerClass(MacVendorsTrap.self)
        defer { URLProtocol.unregisterClass(MacVendorsTrap.self) }
        let service = MACVendorLookupService()
        // 10:34:56 is a maker-assigned (not private) prefix with no IEEE assignment
        let vendor = await service.lookupVendorEnhanced(macAddress: "10:34:56:78:90:AB")
        #expect(vendor == nil)
        #expect(MacVendorsTrap.requests.isEmpty)
    }

    @Test("IEEE-listed MAC still has its maker (#384)")
    func listedMACHasItsMaker() async {
        let vendor = await MACVendorLookupService().lookupVendorEnhanced(macAddress: "28:6F:B9:11:22:33")
        #expect(vendor == "Nokia Shanghai Bell Co., Ltd.")
    }

    @Test("Private MAC has no maker, listed prefix bits or not (#385)")
    func privateMACHasNoMaker() async {
        let service = MACVendorLookupService()
        #expect(await service.lookupVendorEnhanced(macAddress: "DA:A1:19:12:34:56") == nil)
        #expect(await service.lookup(macAddress: "02:03:93:AA:BB:CC") == nil)
    }
}

/// Answers every request to macvendors.com that reaches the shared session, and records it.
private final class MacVendorsTrap: URLProtocol {
    private static let seen = OSAllocatedUnfairLock(initialState: [String]())

    static var requests: [String] { seen.withLock { $0 } }

    override static func canInit(with request: URLRequest) -> Bool {
        request.url?.host() == "api.macvendors.com"
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)
        else { return }
        Self.seen.withLock { $0.append(url.path()) }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("Online Maker".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
