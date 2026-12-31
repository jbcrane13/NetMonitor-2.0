import Foundation
import NetMonitorCore
import SystemConfiguration.CaptiveNetwork
import CoreLocation
import Network
@preconcurrency import NetworkExtension

@MainActor
@Observable
final class WiFiInfoService: NSObject, WiFiInfoServiceProtocol {
    private(set) var currentWiFi: WiFiInfo?
    private(set) var isLocationAuthorized: Bool = false
    private(set) var authorizationStatus: CLAuthorizationStatus = .notDetermined

    private let locationManager = CLLocationManager()
    private var retryTask: Task<Void, Never>?

    // MARK: - TTL Cache (VAL-IOS-039)

    /// Minimum interval between NEHotspotNetwork polls to avoid Apple rate limiting.
    private static let cacheTTL: TimeInterval = 1.0
    private var lastFetchTime: Date?
    private var cachedResult: WiFiInfo?

    override init() {
        super.init()
        locationManager.delegate = self
        checkAuthorizationStatus()

        // Force an initial refresh after a short delay
        // NEHotspotNetwork often needs a moment after init
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            await refreshWiFiInfo()
        }
    }

    func requestLocationPermission() {
        locationManager.requestWhenInUseAuthorization()
    }

    func refreshWiFiInfo() {
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            guard let self else { return }
            self.currentWiFi = await self.fetchCurrentWiFi()
        }
    }

    func fetchCurrentWiFi() async -> WiFiInfo? {
        // Return cached result if within TTL window (VAL-IOS-039)
        if let lastFetchTime, let cachedResult,
           Date().timeIntervalSince(lastFetchTime) < Self.cacheTTL {
            return cachedResult
        }

        #if targetEnvironment(simulator)
        let result = mockWiFiInfo()
        lastFetchTime = Date()
        cachedResult = result
        return result
        #else
        // Re-check live status every call. Other flows may request permission
        // via separate CLLocationManager instances, so cached flags can be stale.
        let status = locationManager.authorizationStatus
        authorizationStatus = status
        isLocationAuthorized = status == .authorizedWhenInUse || status == .authorizedAlways

        // Try modern API first. Some devices return nil transiently; a short
        // retry improves reliability without introducing noticeable UI delay.
        // Try up to 3 times with increasing delays
        for attempt in 0..<3 {
            if let info = await fetchWiFiInfoModern() {
                lastFetchTime = Date()
                cachedResult = info
                return info
            }
            if attempt < 2 {
                let delay = Double(attempt + 1) * 0.3 // 300ms, 600ms
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return nil }
            }
        }

        // Fall back to legacy API (no log spam)
        let legacyResult = fetchWiFiInfoLegacy()
        if let legacyResult {
            lastFetchTime = Date()
            cachedResult = legacyResult
        }
        return legacyResult
        #endif
    }

    private func checkAuthorizationStatus() {
        authorizationStatus = locationManager.authorizationStatus
        isLocationAuthorized = authorizationStatus == .authorizedWhenInUse ||
                               authorizationStatus == .authorizedAlways

        #if targetEnvironment(simulator)
        refreshWiFiInfo()
        #else
        if isLocationAuthorized {
            refreshWiFiInfo()
        }
        #endif
    }

    // MARK: - Modern API (iOS 14+)

    private func fetchWiFiInfoModern() async -> WiFiInfo? {
        // Check location authorization first
        let authStatus = locationManager.authorizationStatus
        guard authStatus == .authorizedWhenInUse || authStatus == .authorizedAlways,
              let network = await NEHotspotNetwork.fetchCurrent() else {
            return nil
        }

        // signalStrength is 0.0-1.0 representing 0-100%
        // Note: iOS often returns 0.0 even when connected with good signal
        // If we have an SSID but signalStrength is 0, mark it as unavailable
        let strength = network.signalStrength

        let signalStrengthPercent: Int?
        let signalDBm: Int?

        if strength > 0 {
            let clamped = max(0.0, min(1.0, strength))
            let percent = Int(clamped * 100)
            signalStrengthPercent = percent
            signalDBm = Self.percentToApproxDBm(percent)
        } else {
            // signalStrength is 0.0 - could be very weak or iOS not reporting
            // Return nil to indicate unavailable, rather than -100 dBm
            signalStrengthPercent = nil
            signalDBm = nil
        }

        return WiFiInfo(
            ssid: network.ssid,
            bssid: network.bssid,
            signalStrength: signalStrengthPercent,
            signalDBm: signalDBm,
            channel: nil,
            frequency: nil,
            band: nil,
            securityType: Self.securityLabel(for: network)
        )
    }

    // MARK: - Security Type Mapping

    private static func securityLabel(for network: NEHotspotNetwork) -> String {
        // NEHotspotNetworkSecurityType raw values: 0=Open, 1=WEP, 2=Personal, 3=Enterprise, 4=Unknown
        switch network.securityType.rawValue {
        case 0:  return "Open"
        case 1:  return "WEP"
        case 2:  return "WPA/WPA2/WPA3"
        case 3:  return "WPA Enterprise"
        default: return "Secured"
        }
    }

    private static func percentToApproxDBm(_ percent: Int) -> Int {
        let clamped = max(0, min(100, percent))
        return Int(-100.0 + (Double(clamped) / 100.0 * 70.0))
    }

    // MARK: - Legacy API (fallback)

    private func fetchWiFiInfoLegacy() -> WiFiInfo? {
        guard let interfaces = CNCopySupportedInterfaces() as? [String],
              let interface = interfaces.first,
              let info = CNCopyCurrentNetworkInfo(interface as CFString) as? [String: Any],
              let ssid = info[kCNNetworkInfoKeySSID as String] as? String else {
            return nil
        }

        let bssid = info[kCNNetworkInfoKeyBSSID as String] as? String

        return WiFiInfo(
            ssid: ssid,
            bssid: bssid,
            signalStrength: nil,
            signalDBm: nil,
            channel: nil,
            frequency: nil,
            band: nil,
            securityType: nil
        )
    }

    // MARK: - Shortcuts-Based WiFi (Heatmap)

    /// Fetches Wi-Fi details via the Apple Shortcuts "Get Network Details" action,
    /// falling back to ``NEHotspotNetwork`` if the shortcut is unavailable or times out.
    ///
    /// The Shortcuts path returns real RSSI (dBm), noise floor, channel, band, and
    /// link speed — data that ``NEHotspotNetwork`` cannot provide. A 3-second timeout
    /// covers the typical ~1.5-2.5s Shortcuts round-trip.
    ///
    /// - Parameter shortcutsProvider: The Shortcuts bridge to use. Defaults to a new instance.
    /// - Returns: A ``WiFiInfo`` with the best available data, or `nil` if both paths fail.
    func fetchWiFiViaShortcuts(
        using shortcutsProvider: ShortcutsWiFiProvider = ShortcutsWiFiProvider()
    ) async throws -> WiFiInfo? {
        // Primary: Shortcuts-based measurement (reliable RSSI, noise, channel)
        if let reading = try? await shortcutsProvider.fetchWiFiSignal(
            timeout: ShortcutsWiFiProvider.defaultTimeout
        ) {
            return ShortcutsWiFiProvider.wifiInfo(from: reading)
        }

        // Fallback: NEHotspotNetwork (SSID + BSSID only, no RSSI on most devices)
        return await fetchCurrentWiFi()
    }

    // MARK: - Simulator Mock

    // periphery:ignore
    private func mockWiFiInfo() -> WiFiInfo {
        WiFiInfo(
            ssid: UITestNetworkMove.isEnabled ? "Example Wi-Fi \(UITestNetworkMove.hasMoved ? "B" : "A")" : "Simulator WiFi",
            bssid: "00:00:00:00:00:00",
            signalStrength: nil,
            signalDBm: -45,
            channel: 6,
            frequency: nil,
            band: .band2_4GHz,
            securityType: "WPA3"
        )
    }
}

extension WiFiInfoService: CLLocationManagerDelegate {
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            checkAuthorizationStatus()
        }
    }
}

// WiFiInfoServiceProtocol conformance declared in ServiceProtocols.swift
