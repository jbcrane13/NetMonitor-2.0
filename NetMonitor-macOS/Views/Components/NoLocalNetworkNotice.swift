import SwiftUI

/// Beside a Scan button whose scan was refused for want of a local network (#926).
struct NoLocalNetworkNotice: View {
    let identifier: String

    var body: some View {
        Label("Not connected to a local network", systemImage: "wifi.slash")
            .font(.system(size: 11))
            .foregroundStyle(MacTheme.Colors.labelSecondary)
            .accessibilityIdentifier(identifier)
    }
}
