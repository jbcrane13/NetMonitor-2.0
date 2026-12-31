import NetworkScanKit
import SwiftUI

// MARK: - AppDestination

/// Typed navigation destinations for the iOS app's `NavigationStack` hierarchy.
///
/// Standardizes value-based routing across the Dashboard, Devices, and
/// Network Map tabs. Adding a new destination is a four-step process:
/// 1. Add a case here.
/// 2. Add the corresponding `case` in ``AppDestinationModifier``.
/// 3. Replace the legacy `NavigationLink(destination:)` at the call site with
///    `NavigationLink(value: AppDestination.<case>)`.
/// 4. Make sure the originating `NavigationStack` has `.appDestinations()`
///    installed on its root content.
enum AppDestination: Hashable {
    /// `networkID` and `macAddress` describe the tapped device as the list showed it, so detail
    /// opens that network's saved row even for a cached result (#463), and `listed` is what the page
    /// shows when there is no row to open (#720).
    case deviceDetail(ipAddress: String, networkID: UUID?, macAddress: String?, listed: ListedIdentity)
    /// A link that carries `LocalDevice.id` (#584): opens that saved row even after DHCP gave
    /// its address to another device.
    case savedDevice(id: UUID)
    case ping(host: String)
    case portScanner(host: String)
    case dnsLookup(domain: String)
    case wakeOnLAN(mac: String)
    case speedTest
    case heatmapSurvey

    /// The page of a scan's list entry.
    static func listed(_ device: DiscoveredDevice) -> AppDestination {
        .deviceDetail(
            ipAddress: device.ipAddress, networkID: device.networkProfileID, macAddress: device.macAddress,
            listed: ListedIdentity(name: device.displayName, maker: device.maker)
        )
    }
}

/// Who a list says a device is (#720): shown on its page, never saved.
struct ListedIdentity: Hashable {
    let name: String
    let maker: String?
}

// MARK: - View Modifier

private struct AppDestinationModifier: ViewModifier {
    func body(content: Content) -> some View {
        content.navigationDestination(for: AppDestination.self) { destination in
            switch destination {
            case .deviceDetail(let ip, let networkID, let mac, let listed):
                DeviceDetailView(ipAddress: ip, networkID: networkID, macAddress: mac, listed: listed)
            case .savedDevice(let id):
                DeviceDetailView(deviceID: id)
            case .ping(let host):
                PingToolView(initialHost: host)
            case .portScanner(let host):
                PortScannerToolView(initialHost: host)
            case .dnsLookup(let domain):
                DNSLookupToolView(initialDomain: domain)
            case .wakeOnLAN(let mac):
                WakeOnLANToolView(initialMacAddress: mac)
            case .speedTest:
                SpeedTestToolView()
            case .heatmapSurvey:
                HeatmapSurveyView()
            }
        }
    }
}

extension View {
    /// Registers the canonical ``AppDestination`` map on this view's enclosing
    /// `NavigationStack`. Apply once at the root of every tab that uses
    /// value-based `NavigationLink(value:)` to ``AppDestination``.
    func appDestinations() -> some View {
        modifier(AppDestinationModifier())
    }
}
