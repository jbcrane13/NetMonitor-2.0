import SwiftUI

/// Beside a Scan button whose scan was refused for want of a local network (#926).
struct NoLocalNetworkNotice: View {
    let identifier: String
    let recheck: @MainActor () -> Void

    var body: some View {
        Label("Not connected to a local network", systemImage: "wifi.slash")
            .font(.system(size: 11))
            .foregroundStyle(MacTheme.Colors.labelSecondary)
            .accessibilityIdentifier(identifier)
            .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in recheck() }
    }
}
