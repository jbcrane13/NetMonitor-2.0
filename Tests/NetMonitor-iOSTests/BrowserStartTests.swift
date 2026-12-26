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
    /// What the browser asked for. Apart from `Phone`, so the maker closure needn't capture it.
    @MainActor
    private final class Shelf {
        var made: [NWBrowser] = []
        var fakes: [HeldBrowser] = []
    }

    @MainActor
    private final class Phone {
        private let shelf = Shelf()
        var browser: MacBrowser?

        var made: [NWBrowser] {
            shelf.made
        }

        var fakes: [HeldBrowser] {
            shelf.fakes
        }

        init(held: Bool = false) {
            browser = MacBrowser { [shelf] real in
                shelf.made.append(real)
                let fake = HeldBrowser(held: held, after: shelf.fakes.last)
                shelf.fakes.append(fake)
                return fake
            }
        }

        /// Calls a browser handler and waits until the main actor has dealt with it.
        func deliver(_ callback: () -> Void) async {
            var handled = false
            browser?.onCallback = { handled = true }
            callback()
            await waitUntil({ handled }, timeout: stallTolerance)
            browser?.onCallback = nil
            #expect(handled, "the callback was never handled")
        }

        func releaseStarts() {
            fakes.forEach { $0.release() }
        }
    }

    @Test func startReturnsWhileTheBrowserStartIsHeld() async {
        let phone = Phone(held: true)

        phone.browser?.start()

        #expect(phone.browser?.isBrowsing == true)
        await waitUntil({ phone.fakes[0].entered }, timeout: stallTolerance)
        #expect(phone.fakes[0].ranOnMain == false, "the start ran on the main thread")
        #expect(phone.fakes[0].started == false)
        phone.releaseStarts()
        await waitUntil({ phone.fakes[0].started }, timeout: stallTolerance)
        #expect(phone.fakes[0].started)
    }

    @Test func aStopDuringASlowStartCancelsOnceItReturns() async {
        let phone = Phone(held: true)
        phone.browser?.start()
        // A stop before the queued start begins means it never starts: wait until it is under way.
        await waitUntil({ phone.fakes[0].entered }, timeout: stallTolerance)
        #expect(phone.fakes[0].entered)

        phone.browser?.stop()
        phone.releaseStarts()

        await waitUntil({ phone.fakes[0].cancelled }, timeout: stallTolerance)
        #expect(phone.fakes[0].cancelled)
        #expect(phone.browser?.isBrowsing == false)
    }

    @Test func aRestartDuringASlowStartLeavesOnlyTheNewBrowser() async {
        let phone = Phone(held: true)
        phone.browser?.start()
        await waitUntil({ phone.fakes[0].entered }, timeout: stallTolerance)

        phone.browser?.start()
        phone.releaseStarts()

        await waitUntil({ phone.fakes[1].started }, timeout: stallTolerance)
        #expect(phone.fakes[1].started)
        #expect(!phone.fakes[1].cancelled)
        #expect(phone.fakes[0].cancelled)
        #expect(phone.fakes[1].followedCancel, "the new browser started before the old one was cancelled")
    }

    @Test func releasingTheOwnerCancelsItsBrowser() async {
        let phone = Phone()
        phone.browser?.start()
        await waitUntil({ phone.fakes[0].started }, timeout: stallTolerance)

        phone.browser = nil

        await waitUntil({ phone.fakes[0].cancelled }, timeout: stallTolerance)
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
        prompt = nil
        await waitUntil({ fake.entered }, timeout: stallTolerance)
        #expect(fake.entered)
        #expect(fake.ranOnMain == false, "the start ran on the main thread")
        // Lets the main actor run anything due: a delay counted from the tap would begin here.
        await waitUntil({ wait.entered }, timeout: .milliseconds(200))
        #expect(!wait.entered, "the two seconds ran before the start returned")
        fake.release()

        await waitUntil({ wait.entered }, timeout: stallTolerance)
        #expect(fake.started)
        #expect(!fake.cancelled)
        wait.finish()
        await waitUntil({ fake.cancelled }, timeout: stallTolerance)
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
        await waitUntil({ made[0].cancelled }, timeout: stallTolerance)
        prompt.ask()
        await waitUntil({ made.count == 2 }, timeout: stallTolerance)
        #expect(made.count == 2, "a tap after the first ended asks again")
    }
}

/// A browser whose start, when held, blocks until the test releases it. It records the thread it
/// was started on; on the main thread it doesn't block, as nothing could release it there.
private final class HeldBrowser: BonjourBrowsing, @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private let held: Bool
    private var mainThread: Bool?
    private var hasStarted = false
    private var hasCancelled = false
    private let previous: HeldBrowser?
    private var sawPreviousCancelled = false

    init(held: Bool, after previous: HeldBrowser? = nil) {
        self.held = held
        self.previous = previous
    }

    /// Whether the previous browser was already cancelled when this one's start ran.
    var followedCancel: Bool {
        lock.withLock { sawPreviousCancelled }
    }

    var entered: Bool {
        lock.withLock { mainThread != nil }
    }

    /// Nil until a start began.
    var ranOnMain: Bool? {
        lock.withLock { mainThread }
    }

    var started: Bool {
        lock.withLock { hasStarted }
    }

    var cancelled: Bool {
        lock.withLock { hasCancelled }
    }

    func release() {
        gate.signal()
    }

    func start(queue _: DispatchQueue) {
        let onMain = Thread.isMainThread
        let followed = previous?.cancelled ?? false
        lock.withLock {
            sawPreviousCancelled = followed
            mainThread = onMain
        }
        // Never finishes unreleased; the long wait only frees the thread if a test forgets.
        if held, !onMain, gate.wait(timeout: .now() + 120) != .success { return }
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
