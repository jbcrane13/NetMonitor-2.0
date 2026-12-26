import Foundation
import NetMonitorCore
import Network

/// Onboarding's "Allow Access": a Bonjour browse makes iOS ask for Local Network access.
@MainActor final class LocalNetworkPrompt {
    private let makeBrowser: @MainActor () -> any BonjourBrowsing
    private let delay: @Sendable () async -> Void
    private let control = DispatchQueue(label: "com.netmonitor.localnetworkprompt")
    private var isAsking = false

    init(
        makeBrowser: @escaping @MainActor () -> any BonjourBrowsing = {
            NWBrowser(for: .bonjour(type: CompanionLink.serviceType, domain: nil), using: .tcp)
        },
        delay: @escaping @Sendable () async -> Void = { try? await Task.sleep(for: .seconds(2)) }
    ) {
        self.makeBrowser = makeBrowser
        self.delay = delay
    }

    /// Once asked, the browse always starts, off the main actor, and is cancelled `delay` after
    /// its start returned, whether or not the page is still there. A tap meanwhile does nothing.
    func ask() {
        guard !isAsking else { return }
        isAsking = true
        let browser = makeBrowser()
        let handle = BrowseHandle(BrowseSession(control: control))
        handle.session.start([CompanionLink.serviceType], results: .global(qos: .userInitiated), make: { _ in browser }, then: { [weak self, delay] in
            Task { @MainActor [weak self] in
                await delay()
                // Releasing the handle cancels the browse, so it is held until here.
                withExtendedLifetime(handle) {}
                self?.isAsking = false
            }
        })
    }
}
