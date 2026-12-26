import Foundation
import NetMonitorCore
import Network
import os
import Testing
@testable import NetMonitor_iOS

/// #887: the iPhone's browsers start off the main actor. Fake browsers only: no DNS-SD and no
/// Local Network prompt.
@Suite("iPhone browser starts", .serialized)
@MainActor
struct BrowserStartTests {
    /// A browser for the Mac whose real `NWBrowser`s are kept, never started, so a test can call
    /// their handlers as the system would.
    @MainActor
    private final class Phone {
        var made: [NWBrowser] = []
        var fakes: [HeldBrowser] = []
        var browser: MacBrowser?
        private let held: Bool

        init(held: Bool = false) {
            self.held = held
            browser = MacBrowser { [unowned self] real in
                made.append(real)
                fakes.append(HeldBrowser(held: held))
                return fakes[fakes.count - 1]
            }
        }

        /// Calls a browser handler and returns once the main actor has dealt with it.
        func deliver(_ callback: () -> Void) async {
            await withCheckedContinuation { handled in
                browser?.onCallback = { [weak self] in
                    self?.browser?.onCallback = nil
                    handled.resume()
                }
                callback()
            }
        }

        func releaseStarts() {
            fakes.forEach { $0.release() }
        }
    }

    @Test func startReturnsWhileTheBrowserStartIsHeld() async {
        let phone = Phone(held: true)

        phone.browser?.start()

        #expect(phone.fakes[0].started == false, "start() waited for the browser")
        #expect(phone.browser?.isBrowsing == true)
        phone.releaseStarts()
        await waitUntil { phone.fakes[0].started }
        #expect(phone.fakes[0].started)
    }

    @Test func aStopDuringASlowStartCancelsOnceItReturns() async {
        let phone = Phone(held: true)
        phone.browser?.start()
        // A stop before the queued start begins means it never starts: wait until it is under way.
        await waitUntil { phone.fakes[0].entered }
        #expect(phone.fakes[0].entered)

        phone.browser?.stop()
        phone.releaseStarts()

        await waitUntil { phone.fakes[0].cancelled }
        #expect(phone.fakes[0].cancelled)
        #expect(phone.browser?.isBrowsing == false)
    }

    @Test func aRestartDuringASlowStartLeavesOnlyTheNewBrowser() async {
        let phone = Phone(held: true)
        phone.browser?.start()
        await waitUntil { phone.fakes[0].entered }

        phone.browser?.start()
        phone.releaseStarts()

        await waitUntil({ phone.fakes[1].started }, timeout: .seconds(5))
        #expect(phone.fakes[1].started)
        #expect(!phone.fakes[1].cancelled)
        #expect(phone.fakes[0].cancelled)
    }

    @Test func releasingTheOwnerCancelsItsBrowser() async {
        let phone = Phone()
        phone.browser?.start()
        await waitUntil { phone.fakes[0].started }

        phone.browser = nil

        await waitUntil { phone.fakes[0].cancelled }
        #expect(phone.fakes[0].cancelled)
    }

    /// On main, leaving the pairing detail page and coming back said "No Macs Found" mid-search.
    @Test func aReplacedBrowsersCancelledStateLeavesTheNewOneBrowsing() async {
        let phone = Phone()
        phone.browser?.start()
        phone.browser?.start()

        await phone.deliver { phone.made[0].stateUpdateHandler?(.cancelled) }

        #expect(phone.browser?.isBrowsing == true)
    }

    /// On main, results already on their way replaced the list after the browse had stopped.
    @Test func aStoppedBrowsersLateResultsLeaveTheListAlone() async {
        let phone = Phone()
        phone.browser?.start()
        phone.browser?.add(
            DiscoveredMac(id: "mac", name: "Test Mac", macID: nil, protocolVersion: nil),
            endpoint: .hostPort(host: .ipv4(.loopback), port: 9)
        )
        phone.browser?.stop()

        await phone.deliver { phone.made[0].browseResultsChangedHandler?([], []) }

        #expect(phone.browser?.discoveredMacs.map(\.name) == ["Test Mac"])
    }

    @Test func aStoppedBrowserReportsNoFailure() async {
        let phone = Phone()
        var failures = 0
        phone.browser?.onFailure = { _ in failures += 1 }
        phone.browser?.start()
        phone.browser?.stop()

        await phone.deliver { phone.made[0].stateUpdateHandler?(.failed(.dns(-65563))) }

        #expect(failures == 0)
    }

    // MARK: - Onboarding's prompt

    /// Allow Access, then Continue at once: the browse must still run, or no prompt appears.
    @Test func thePromptStartsAndLastsAfterItsStartEvenWithThePageGone() async {
        let fake = HeldBrowser(held: true)
        let wait = Wait()
        var prompt: LocalNetworkPrompt? = LocalNetworkPrompt(makeBrowser: { fake }, delay: { await wait.run() })
        prompt?.ask()
        #expect(fake.started == false, "ask() waited for the browser")

        prompt = nil
        await waitUntil { fake.entered }
        #expect(fake.entered)
        // Lets the main actor run anything due: a delay counted from the tap would begin here.
        await waitUntil({ wait.entered }, timeout: .milliseconds(200))
        #expect(!wait.entered, "the two seconds ran before the start returned")
        fake.release()

        await waitUntil { wait.entered }
        #expect(fake.started)
        #expect(!fake.cancelled)
        wait.finish()
        await waitUntil { fake.cancelled }
        #expect(fake.cancelled)
    }

    @Test func aSecondTapWhileThePromptRunsDoesNothing() async {
        let wait = Wait()
        var made: [HeldBrowser] = []
        let prompt = LocalNetworkPrompt(makeBrowser: {
            made.append(HeldBrowser(held: false))
            return made[made.count - 1]
        }, delay: { await wait.run() })

        prompt.ask()
        prompt.ask()

        #expect(made.count == 1)
        wait.finish()
        await waitUntil { made[0].cancelled }
        prompt.ask()
        await waitUntil { made.count == 2 }
        #expect(made.count == 2, "a tap after the first ended asks again")
    }
}

/// A browser whose start blocks until released, or 2 s, so a start on the main actor can't hang the run.
private final class HeldBrowser: BonjourBrowsing, @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private let held: Bool
    private var hasStarted = false
    private var hasEntered = false
    private var hasCancelled = false

    init(held: Bool) {
        self.held = held
    }

    var started: Bool {
        lock.withLock { hasStarted }
    }

    var entered: Bool {
        lock.withLock { hasEntered }
    }

    var cancelled: Bool {
        lock.withLock { hasCancelled }
    }

    func release() {
        gate.signal()
    }

    func start(queue _: DispatchQueue) {
        lock.withLock { hasEntered = true }
        if held {
            _ = gate.wait(timeout: .now() + 2)
        }
        lock.withLock { hasStarted = true }
    }

    func cancel() {
        lock.withLock { hasCancelled = true }
    }
}

/// The injected two seconds: the test sees it begin and decides when it ends.
private final class Wait: Sendable {
    private let began = OSAllocatedUnfairLock(initialState: false)
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() {
        (stream, continuation) = AsyncStream.makeStream()
    }

    var entered: Bool {
        began.withLock { $0 }
    }

    func run() async {
        began.withLock { $0 = true }
        for await _ in stream {
            break
        }
    }

    func finish() {
        continuation.yield()
        continuation.finish()
    }
}
