#if os(macOS)
import CoreWLAN
import Foundation
@testable import NetMonitorCore
import Testing

/// #1229: a Mac mini's `en0` is its cable, a MacBook's is its Wi-Fi.
@Suite("Wired Mac connection type (#1229)")
struct WiredMacConnectionTypeTests {
    /// Only the type leaves this: a failed check prints what it holds, and the networks hold real addresses.
    private static func detectedEn0() -> ConnectionType? {
        NetworkProfileManager.detectActiveProfiles().first { $0.interfaceName == "en0" }?.connectionType
    }

    @Test(.enabled("en0 isn't live on this Mac") { detectedEn0() != nil })
    func thisMacsEn0IsWiFiExactlyWhenCoreWLANNamesIt() {
        let type = Self.detectedEn0(), isWiFi = CWWiFiClient.shared().interface()?.interfaceName == "en0"
        #expect(type == (isWiFi ? .wifi : .ethernet))
    }
}
#endif
