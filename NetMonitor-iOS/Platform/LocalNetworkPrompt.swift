import Foundation
import NetMonitorCore
import Network

/// Onboarding's "Allow Access": a Bonjour browse makes iOS ask for Local Network access.
@MainActor final class LocalNetworkPrompt {
    private let makeBrowser: @MainActor () -> any BonjourBrowsing
    private let delay: @Sendable () async -> Void

    init(
        makeBrowser: @escaping @MainActor () -> any BonjourBrowsing = {
            NWBrowser(for: .bonjour(type: "_netmon._tcp", domain: nil), using: .tcp)
        },
        delay: @escaping @Sendable () async -> Void = { try? await Task.sleep(for: .seconds(2)) }
    ) {
        self.makeBrowser = makeBrowser
        self.delay = delay
    }

    func ask() {
        let browser = makeBrowser()
        browser.start(queue: .global(qos: .userInitiated))
        Task { [delay] in
            await delay()
            browser.cancel()
        }
    }
}
