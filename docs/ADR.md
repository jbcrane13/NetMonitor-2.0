# Architecture Decision Records — NetMonitor iOS

A running log of significant architecture and design decisions. Both Daneel (OpenClaw) and Claude Code sessions should consult this before making structural changes, and append new entries when decisions are made.

**Format:** Date → Decision → Context → Consequences

---

## ADR-001: XcodeGen for project management
**Date:** 2026-02-09  
**Status:** Active  
**Decision:** Use XcodeGen (`project.yml`) instead of manually maintaining the `.xcodeproj`.  
**Context:** Multiple agents and Blake all modify the project; merge conflicts in `.xcodeproj` are painful.  
**Consequences:**
- Run `xcodegen generate` after any project.yml change
- Run `xcodegen generate` after adding **any new source file**, even if `project.yml` itself didn't change — the xcodeproj won't know about the file otherwise and "Cannot find type in scope" errors result at build time (confirmed 2026-02-24: `EventListenerService.swift` was added without regenerating)
- Build settings like `DEVELOPMENT_TEAM`, `CODE_SIGN_ENTITLEMENTS` must be in `project.yml` or they get wiped on regeneration
- `.xcodeproj` is gitignored (regenerated)

---

## ADR-002: Swift 6 strict concurrency from day one
**Date:** 2026-02-09  
**Status:** Active  
**Decision:** `SWIFT_STRICT_CONCURRENCY: complete` and Swift 6.0 language mode.  
**Context:** Prevents data races; forces explicit isolation decisions upfront rather than retrofitting later.  
**Consequences:**
- All types crossing isolation boundaries must be `Sendable`
- UI-bound services/VMs are `@MainActor @Observable`
- Network-heavy services that need true parallelism use `actor`
- Some `nonisolated(unsafe)` and `@unchecked Sendable` workarounds exist — these should be documented (see ADR-010)

---

## ADR-003: ICMP-primary ping with TCP fallback
**Date:** 2026-02-10 (revised 2026-02-16)
**Status:** Active
**Decision:** PingService uses ICMP echo (`SOCK_DGRAM/IPPROTO_ICMP`) as the primary ping method and falls back to TCP connect probes (ports 443, 80, 22) only when ICMP socket creation fails.
**Context:** Originally TCP-only because iOS raw sockets require special entitlements. However, `SOCK_DGRAM` ICMP sockets are unprivileged and App Store approved — no entitlements needed. ICMP gives accurate sub-millisecond RTT via `ContinuousClock`, whereas TCP handshake timing via NWConnection adds ~70ms of framework overhead.
**Consequences:**
- ICMP latency matches what users expect from `ping` (true network RTT)
- TCP fallback preserves reachability on Simulator and environments where ICMP socket creation fails
- `ICMPSocket` actor manages BSD socket lifecycle with dedicated I/O dispatch queue

---

## ADR-004: NetworkScanKit as local Swift package
**Date:** 2026-02-14  
**Status:** Active  
**Decision:** Extract scan infrastructure into a local SPM package (`Netmonitor/NetworkScanKit/`).  
**Context:** Scan logic (ARP, Bonjour, TCP probe, SSDP, reverse DNS) was tangled inside `DeviceDiscoveryService` (936 lines). Needed composable scan phases for the 2.0 shared-codebase goal.  
**Consequences:**
- `ScanPhase` protocol + `ScanEngine` actor + `ScanPipeline` orchestrator
- Types like `DiscoveredDevice`, `ScanAccumulator`, `ConnectionBudget` moved to package
- App files must `import NetworkScanKit` for moved types
- Package resolves as `XCLocalSwiftPackageReference` in the xcodeproj

---

## ADR-005: ARP cache scanning for device discovery
**Date:** 2026-02-14  
**Status:** Active  
**Decision:** Use UDP probe + BSD sysctl ARP cache read as the primary device discovery mechanism.  
**Context:** Competitive analysis showed ARP scanning finds significantly more devices than TCP probing alone (34 devices vs ~15). It's the technique used by Fing, Net Analyzer, etc.  
**Consequences:**
- BSD routing types defined inline (iOS SDK doesn't export `<net/route.h>`)
- ARP phase runs first, overlapped with Bonjour
- Found devices skip TCP probing (saves NWConnections and heat)

---

## ADR-006: Tiered Bonjour browsing
**Date:** 2026-02-14  
**Status:** Active  
**Decision:** Browse high-yield Bonjour service types (HTTP, SMB, SSH, AirPlay) immediately; defer low-yield types by 3-5 seconds.  
**Context:** Browsing 18 service types simultaneously creates resource pressure during the scan's critical window. Most useful results come from ~6 types.  
**Consequences:**
- Tier 1 (6 types): immediate
- Tier 2 (12 types): delayed 3s
- 30s timeout auto-finishes discovery to prevent hung streams

### Update 2026-12-25 (#776, part 2)

**Decision:** Browse the six high-yield Bonjour service types immediately. Schedule the 12 remaining types after 0.5 s, previously 3 s.

**Context:** The scan can leave an empty Bonjour browse at 2 s. A 3 s delay kept the later types out of quiet scans. Starting them at 0.5 s gives them up to about 1.5 s to deliver results before the earliest quiet exit. A busy app can delay browser startup or result delivery, so that window is not guaranteed. The empty-browse exit and the 30 s discovery timeout stay the same.

**Consequences:**
- Admit the first six service types before the later types, keeping arrival order inside each group. Use that order at every list size and keep the 100-service cap.
- Publish first-tier results, then later results, then repeat the first tier. This gives first-tier names priority and lets first-tier models and makers win when present.
- The original resource-pressure rationale had no measurements. In 20 alternating Mac loopback trials with local fixtures (10 per schedule), changing the delay from 3 s to 0.5 s moved the first six types' median first result from 286.58 ms to 277.02 ms and the median longest main-thread stall from 13.80 ms to 13.91 ms. All 180 browsers reached ready in each arm. Median process CPU over 4.6 s moved from 139.64 ms to 147.43 ms, and median peak resident memory was 11.09 MiB in both arms. The check used loopback with peer-to-peer disabled. Peer-to-peer radio cost on iPhone remains unmeasured and is tracked in [#850](https://github.com/jbcrane13/NetMonitor-2.0/issues/850).
- A quiet scan that finds nothing has no reply that could become a device: TXT-only replies still enrich models, and replies from any of the other 11 later types restart the quiet timer even if they later fail to resolve or belong to another subnet.
- Above the 100-service cap, giving the first six types priority can displace a later-type reply that the old arrival-order cap included.
- On busy networks, earlier later-tier replies can leave a shorter browse. A device that answers very late may be missed. The busy-network iPhone check is tracked in [#850](https://github.com/jbcrane13/NetMonitor-2.0/issues/850).

---

## ADR-007: Generation-based stale callback prevention
**Date:** 2026-02-15  
**Status:** Active  
**Decision:** Use monotonically increasing generation IDs in `BonjourDiscoveryService` (and `BonjourDiscoveryToolViewModel`) to prevent stale NWBrowser callbacks from prior sessions from polluting current results.  
**Context:** Bonjour discovery tool kept breaking because callbacks from cancelled browsers arrived after a new discovery had started. `onTermination` calling `stopDiscovery()` also caused re-entrancy.  
**Consequences:**
- Every browser callback checks `self.generation == gen` before processing
- `onTermination` removed from AsyncStream — teardown is explicit only
- ViewModel uses `runID` to prevent stale tasks from resetting state

---

## ADR-008: ViewModels own services via @State, not singletons
**Date:** 2026-02-09  
**Status:** Active (with exceptions)  
**Decision:** Views create ViewModels via `@State`, ViewModels create services in `init()`. Avoid global singletons where possible.  
**Context:** Testability and lifecycle clarity. Each tool screen manages its own service lifecycle.  
**Consequences:**
- Some services (NetworkMonitorService, WiFiInfoService) are still effectively singletons because they monitor global state
- DI via protocol injection in ViewModel init (e.g., `BonjourDiscoveryToolViewModel(bonjourService:)`)
- Architecture review (2026-02-15) flagged that `DeviceDetailViewModel` needs DI added

---

## ADR-009: Beads for task tracking
**Date:** 2026-02-14  
**Status:** Active  
**Decision:** All work tracked via **GitHub Issues** (`gh` CLI, repo: `jbcrane13/NetMonitor-2.0`) — every fix/feature gets an issue, status updates via labels, issue numbers in commit messages.  
**Context:** Multiple agents working on the codebase need a shared task tracking system. Previously used beads (`bd` CLI) — migrated to GitHub Issues April 2026.  
**Consequences:**
- GitHub Issues with label schema (type, priority, status, agent)
- `gh issue create`, `gh issue edit`, `gh issue close` workflow
- Milestones for phases, assignees for ownership

---

## ADR-010: Architecture review phases (2026-02-15)
**Date:** 2026-02-15  
**Status:** Active  
**Decision:** Four-phase remediation plan from comprehensive architecture review:
- **Phase 1 (P0-P1):** Safety fixes — scanTask assignment, @MainActor on ThemeManager, BackgroundTaskService race, DNSLookupService isolation, ContentView ThemeManager @State
- **Phase 2 (P2):** DI/Protocol cleanup — extract Phase enum, add DI to DeviceDetailViewModel, route MacConnectionService through ViewModels
- **Phase 3 (P2-P3):** Consolidation — centralize UserDefaults keys, extract shared utilities, replace deprecated OSAtomicAdd64, extract pruneExpiredData
- **Phase 4 (P3-P4):** Polish — os.Logger, document unsafe markers, evaluate singletons, re-export NetworkScanKit types, make stop() async, refactor DNS

**Context:** Full services architecture review (324-line `ARCHITECTURE-REVIEW.md`) identified ~3,000 NWConnection churn as primary heat source, threading model issues, and consolidation opportunities.  
**Consequences:**
- 22 GitHub issues created with dependency relationships
- Phase 1 blocks Phase 2 blocks Phase 3 blocks Phase 4
- Epic issues track phase completion

---

## ADR-011: Build number management
**Date:** 2026-02-15  
**Status:** Active  
**Decision:** `CURRENT_PROJECT_VERSION` in `project.yml` is a baseline; actual build numbers for TestFlight are passed via CLI (`CURRENT_PROJECT_VERSION=N`). Always check ASC API for the latest build number before uploading.  
**Context:** Build numbers must be monotonically increasing on App Store Connect. Multiple agents uploading without checking led to rejected builds.  
**Consequences:**
- Query ASC API before archive: `filter[app]=6759060947&sort=-version&limit=1`
- Pass `CURRENT_PROJECT_VERSION=<next>` on the `xcodebuild archive` CLI
- iOS App ID: 6759060947, macOS App ID: 6759060882

---

## ADR-012: Export compliance and signing in project.yml
**Date:** 2026-02-15  
**Status:** Active  
**Decision:** `DEVELOPMENT_TEAM`, `ITSAppUsesNonExemptEncryption`, and `CODE_SIGN_ENTITLEMENTS` are set in `project.yml` so they survive xcodegen regeneration.  
**Context:** These kept getting wiped every time xcodegen ran, requiring manual re-entry in Xcode.  
**Consequences:**
- `DEVELOPMENT_TEAM: 32XZRDTGK3` at project level (all targets)
- `CODE_SIGN_ENTITLEMENTS: Netmonitor/Netmonitor.entitlements` on main target only (not widget)
- `ITSAppUsesNonExemptEncryption: NO` at project level
- No more "select a development team" errors after regeneration

---

## ADR-013: GatewayService/PublicIPService remain fresh-instance (no singleton)
**Date:** 2026-02-15
**Status:** Active
**Decision:** Keep GatewayService and PublicIPService as fresh instances created via DI defaults in ViewModel `init()`. Do not introduce singletons.
**Context:** Architecture review issue `NetMonitor-iOS-rnx` flagged that GatewayService (5 instantiation sites) and PublicIPService (2 sites) create independent instances that don't share cached results. Evaluation found this is the correct pattern:

- **GatewayService** performs a single LAN TCP connection (<10ms). No caching, no long-lived state. The three ViewModels (Dashboard, Map, Tools) live on separate tabs — only the active tab calls `detectGateway()`. SwiftUI `@State` preserves VM instances across tab switches, so services aren't constantly recreated.
- **PublicIPService** is only used in DashboardViewModel (one ViewModel). Its 5-minute per-instance cache prevents excessive API calls during auto-refresh. BackgroundTaskService correctly uses fresh instances since background tasks have separate lifecycles.
- Services that ARE singletons (`NetworkMonitorService`, `DeviceDiscoveryService`, `MacConnectionService`) hold long-lived NWPathMonitor connections, discovered device lists, or persistent connections — genuinely shared state. Gateway/PublicIP are stateless query services.

**Consequences:**
- Reinforces ADR-008 pattern: ViewModels own services via `@State`, not singletons
- No new shared mutable state introduced
- Negligible duplicate network cost (LAN TCP vs external API with cache)
- Consistent with Phase 1-3 direction of moving away from singletons toward DI

---

## ADR-014: ICMP latency enrichment in scan pipeline
**Date:** 2026-02-16
**Status:** Active
**Decision:** Add `ICMPLatencyPhase` to the `DeviceDiscoveryService` scan pipeline (after TCP+SSDP, before Reverse DNS). ICMP measurements overwrite TCP-based latency for all discovered devices.
**Context:** Scan latency was consistently ~70ms higher than standalone ping tests. Root cause: `DeviceDiscoveryService` built a custom pipeline omitting `ICMPLatencyPhase` (which existed in `ScanPipeline.standard()` but wasn't used). All device latency came from NWConnection TCP handshake timing, which is inflated by framework overhead, dispatch queue congestion (40 hosts x 3 ports = 120 concurrent NWConnections on shared `scanQueue`), and `Date()` wall-clock vs `ContinuousClock` precision. Bead: `NetMonitor-iOS-qbx`.
**Consequences:**
- Pipeline order: ARP+Bonjour → TCP+SSDP → **ICMP Latency** → Reverse DNS
- `ScanAccumulator` gained `allDeviceIPs()` and `replaceLatency()` so ICMP overwrites TCP measurements
- ICMP uses single-socket ping sweep on dedicated serial queue (`icmpQueue`) — no async suspension between reads ensures accurate timing
- Removed broken `identifier` check from `ICMPLatencyPhase.pingSweep()` — `SOCK_DGRAM` ICMP sockets have kernel-remapped identifiers, so the check always failed silently. Sequence-number matching is sufficient since the kernel filters responses per-socket
- TCP latency preserved as fallback when ICMP socket creation fails (e.g., Simulator)
- Adds ~2s to scan time (ICMP collect timeout) but produces accurate latency

---

## ADR-015: Set Target quick action with shared TargetManager
**Date:** 2026-02-16
**Status:** Active
**Decision:** Replace the "Monitor Network" quick action on the Tools tab with a "Set Target" button backed by a `TargetManager` singleton. The selected target pre-fills the input field in Ping, Traceroute, DNS Lookup, Port Scanner, and WHOIS tools.
**Context:** The "Monitor Network" quick action was redundant — it navigated to `NetworkMapView`, which already has its own tab (Map). The space is better used for a target management feature that reduces repetitive typing when investigating a specific host across multiple tools. Blake identified this during 1.0 final polish.
**Consequences:**
- `TargetManager` is `@MainActor @Observable` singleton with `currentTarget` (in-memory, resets on launch) and `savedTargets` (persisted to UserDefaults, max 10)
- `ToolDestination.view` reads `TargetManager.shared.currentTarget` and passes it as `initialHost`/`initialDomain` to each applicable tool view
- `TracerouteToolViewModel` and `WHOISToolViewModel` gained `initialHost`/`initialDomain` init params (Ping, DNS, PortScanner already had them)
- Tools that don't take a host/domain target (Bonjour, Speed Test, Wake on LAN, Web Browser) are unaffected
- "Target Down Alert" and "New Device Detected Alert" removed from Settings (not useful without continuous monitoring)
- Web Browser "Router Admin" bookmark now uses `NetworkUtilities.detectDefaultGateway()` instead of hardcoded `192.168.1.1`

---

## ADR-016: ConnectionBudget deadlock fix and scan-start reset
**Date:** 2026-02-16
**Status:** Active
**Decision:** Fix `ConnectionBudget.release()` to always resume waiters unconditionally, and add a `reset()` call at scan start to reclaim any leaked slots from prior tool usage.
**Context:** Blake reported a reproducible bug: use other tools (ping, port scanner) first, then navigate to network scan for the first time — scan hangs forever, never finds devices. Root cause was a two-part deadlock in `ConnectionBudget`:

1. **Thermal throttle deadlock:** `release()` checked `active < effectiveLimit` before waking waiters. If the device heated up during port scanning, `effectiveLimit` dropped (e.g., 60→30 at `.serious`). Subsequent `release()` calls decremented `active` but refused to wake waiters because `active` was still >= the lowered limit. Waiters were permanently stuck.
2. **`defer { Task { release() } }` slot leaks:** Every acquire/release pair across the codebase (6 call sites) used `defer { Task { await ConnectionBudget.shared.release() } }` — unstructured Tasks for release. When parent tasks are cancelled (e.g., user stops port scanner) or the cooperative pool is saturated, these release Tasks can be delayed or dropped, leaking budget slots.

The scan pipeline uses `withTaskGroup` that waits for ALL phases in a step. If `TCPProbeScanPhase` or `SSDPScanPhase` blocked on `acquire()` waiting for leaked slots, the entire pipeline hung.

**1.0 fix (safe, minimal):**
- `release()`: Removed `active < effectiveLimit` guard — always resumes next waiter when a slot frees
- `reset()`: New method that force-drains all waiters and zeros active count
- `DeviceDiscoveryService.performScan()`: Calls `reset()` at scan start to reclaim leaked slots
- Also fixed `"router"` → `"wifi.router"` SF Symbol (was failing at runtime)

**2.0 fix (proper, requires refactor):**
- Replace `defer { Task { release() } }` pattern with structured concurrency. Each call site should use a helper like `withConnectionSlot { connection in ... }` that guarantees release via `defer { await release() }` in an async context, or uses `withTaskCancellationHandler` to release on cancellation
- Consider making `ConnectionBudget` cancellation-aware: if a task waiting in `acquire()` is cancelled, automatically remove its continuation from the waiters list and don't increment `active`
- Add budget health diagnostics (log warning when active count exceeds threshold for >N seconds)
- Evaluate whether `effectiveLimit` should only affect new `acquire()` calls, never block `release()` from waking waiters (the 1.0 fix already achieves this)

**Consequences:**
- 1.0: Scan always starts with a clean budget — can't be starved by prior tool usage
- 1.0: Slight over-admission possible if reset() fires while tools are still actively using slots (unlikely in practice since scan only starts from user action on a different tab)
- 2.0: Structured `withConnectionSlot` pattern eliminates the leak class entirely

---

## ADR-017: Monorepo with shared SPM packages for 2.0
**Date:** 2026-02-17  
**Status:** Proposed  
**Bead:** NetMonitor-iOS-hib  
**Decision:** Consolidate macOS and iOS apps into a single monorepo with shared Swift Package Manager libraries (`NetMonitorCore`, `NetworkScanKit`), platform-specific app targets, and XcodeGen for project generation.

**Context:**  
NetMonitor exists as two separate repositories — macOS (`~/Projects/NetMonitor`, on App Store as "NetMonitor Pro") and iOS (`~/Projects/NetMonitor-iOS`, 1.0 just submitted). Both apps share ~60% of non-UI code, but the codebases have diverged independently:

- **ICMPSocket** is byte-for-byte identical across both
- **Services** (Traceroute, PortScanner, WOL, SpeedTest, Bonjour, etc.) are 60-95% similar but with different patterns — macOS uses `ContinuationTracker`, shell-based ping, simpler models; iOS uses `ResumeState` actors, ICMP-first ping, `ConnectionBudget`, richer models
- **Models** have diverged naming and raw values (e.g., `ConnectionType.wifi` = `"WiFi"` on macOS vs `"wifi"` on iOS)
- **CompanionMessage** was originally shared via `NetMonitorShared` SPM but iOS copied and evolved it independently
- Bug fixes must be applied twice (e.g., `ConnectionBudget` deadlock fix in ADR-016 only exists on iOS)
- iOS has a complete MVVM architecture with ViewModels, service protocols, and 25+ test files; macOS has logic-in-Views and minimal tests

The 2.0 roadmap goal is: "Shared codebase — expand NetMonitorShared, eliminate cross-platform divergence."

**Alternatives considered:**

1. **Git submodule for shared code:** Rejected — submodule workflows are fragile, version pinning creates sync headaches, and PRs span multiple repos.
2. **Published SPM packages (separate repos):** Rejected — overhead of versioning/publishing for a single-developer project. Local packages in a monorepo give the same modularity with simpler workflows.
3. **Keep separate repos, manually sync:** Rejected — this is the status quo and it's already causing divergence. The ICMPSocket being identical is lucky; most services have drifted.
4. **Multiplatform SwiftUI (single target with `#if os()`):** Rejected — too many View differences (sidebar vs tabs, MenuBar, Widget, macOS Settings panes). Platform targets are cleaner.

**Structure:**
```
NetMonitor-2.0/
├── Packages/
│   ├── NetMonitorCore/      ← shared models, services, utilities
│   └── NetworkScanKit/      ← scan engine (already exists on iOS)
├── NetMonitor-macOS/        ← macOS views, platform services
├── NetMonitor-iOS/          ← iOS views, ViewModels, platform services
├── Tests/
└── project.yml              ← XcodeGen
```

**Key design decisions within this ADR:**
- iOS codebase is the primary source for shared services (newer, better patterns, more tests)
- `ResumeState` (actor-based) replaces `ContinuationTracker` everywhere
- `PingService` uses ICMP socket (iOS approach), not shell-based ping
- `ConnectionType` raw values standardized to lowercase (iOS convention)
- ViewModels remain platform-specific initially; shared business logic lives in services
- WiFi info remains platform-specific (CoreWLAN vs NEHotspotNetwork)
- `CompanionMessage` reunified from `NetMonitorShared` as the single source of truth

**Consequences:**
- All bug fixes to services apply to both platforms automatically
- New features (e.g., WHOIS, DNS Lookup currently iOS-only) become available on macOS "for free"
- macOS app gains: proper MVVM separation, ICMP-based ping, parallel speed test, service protocol DI, `ConnectionBudget` throttling, full test suite
- SwiftData `LocalDevice` model needs schema migration (different field sets between platforms)
- macOS Views require refactoring to work with new model types (biggest effort, ~5-7 days)
- Must preserve existing App Store bundle IDs for continuity
- Old repos archived, not deleted — available for reference/rollback
- Estimated total effort: 3-4 weeks

**Full plan:** `docs/plans/2026-02-17-monorepo-2.0-plan.md`

---

## ADR-018: iOS Phase 3 network switcher and add-network validation flow
**Date:** 2026-02-21  
**Status:** Active  
**Bead:** NM2-lb5  
**Decision:** Use a shared iOS interaction model where Dashboard and Network Map both:
- expose the same network picker behavior (`Auto` or explicit `NetworkProfile`)
- persist selected profile ID in `UserDefaults` (`AppSettings.Keys.selectedNetworkProfileID`)
- trigger profile-scoped scans immediately on switch
- gate manual network creation behind gateway reachability validation (ICMP-primary ping stream)

**Context:**  
Phase 3 required iOS UI parity for multi-network monitoring without introducing divergent behavior across screens. Before this, network profile switching, add-network flows, and scan triggering were not consistently wired through ViewModels. The shipped Phase 3 implementation needed to guarantee that selecting or creating a profile immediately changed scan context, and that invalid remote networks were blocked before being persisted.

**Consequences:**
- `DashboardViewModel` and `NetworkMapViewModel` now own the same selection lifecycle:
  - refresh/sort available profiles (`local` first, then name)
  - restore persisted selection when valid
  - clear invalid persisted IDs when profiles disappear
- `selectNetwork(id:)` in both ViewModels now calls `NetworkProfileManager.switchProfile(id:)` and immediately runs a profile-scoped scan:
  - Dashboard: `deviceDiscoveryService.scanNetwork(profile: selectedNetwork)`
  - Network Map: clears cached devices, then `startScan(forceRefresh: true)` with selected profile
- Add-network creation is centralized behind async validation:
  - trims user input
  - requires non-empty gateway + CIDR
  - runs `PingService.ping(host:count:timeout:)` (`count: 2`, `timeout: 1.5s`)
  - rejects with user-facing error when gateway is unreachable
- New `AddNetworkSheet` provides two sources:
  - "From Discovered Devices" (candidate /24 networks inferred from discovered IPs and gateway hint)
  - "Manual" (gateway, CIDR, display name + Validate & Add action)
- Device lists now show active network context via a network badge in `DeviceListView`
- Test coverage was expanded for this decision surface:
  - Unit: `Tests/NetMonitor-iOSTests/DashboardViewModelTests.swift`
  - Unit: `Tests/NetMonitor-iOSTests/NetworkMapViewModelTests.swift`
  - UI: `Tests/NetMonitor-iOSUITests/DashboardUITests.swift`
  - UI: `Tests/NetMonitor-iOSUITests/NetworkMapUITests.swift`

---

## ADR-019: Swift 6 Sendability patterns for low-level C interop
**Date:** 2026-02-24  
**Status:** Active  
**Decision:** Establish three concrete patterns for Swift 6 Sendability issues that arise at the C/BSD boundary, codified from the 2.0 post-feature build fixes.

**Context:**  
After Phase 3/feature work landed, several Swift 6 strict-concurrency errors and deprecation warnings surfaced across `NetworkScanKit` and `NetMonitorCore`. These are architectural patterns that will recur whenever low-level networking code is added.

**Pattern 1 — Recursive local functions in `AsyncStream` continuations**  
`AsyncStream.init` takes a `@Sendable` closure. Any local function called from inside it (including recursively) must be marked `@Sendable` or the compiler emits "Concurrently-executed local function must be marked as `@Sendable`" + "Capture of `X` with non-Sendable type `() -> ()` in a `@Sendable` closure." Fix: add `@Sendable` to the function declaration.
```swift
// ✅ Correct
@Sendable func receiveNext() { ... receiveNext() }
```

**Pattern 2 — `UnsafeMutableRawPointer` captured in `@Sendable` closures**  
`UnsafeMutableRawPointer` is not `Sendable`. `DispatchQueue.asyncAfter` (and similar DispatchQueue/GCD APIs) take `@Sendable` closures in Swift 6. If a raw pointer needs to be captured, introduce a `nonisolated(unsafe)` local copy immediately before the closure. The `nonisolated(unsafe)` annotation suppresses the Sendability check — use only when you can reason that the pointer's lifetime and ownership are clear and the closure is the sole consumer.
```swift
nonisolated(unsafe) let rawPtrSend = rawPtr
DispatchQueue.global().asyncAfter(...) {
    Unmanaged<T>.fromOpaque(rawPtrSend).release()
}
```

**Pattern 3 — `nonisolated(unsafe)` on types that gained `Sendable` conformance**  
`NWConnection` gained `Sendable` conformance in a recent Network.framework update. Any `nonisolated(unsafe)` annotation on an `NWConnection` constant is now flagged as unnecessary. When the compiler emits "'nonisolated(unsafe)' is unnecessary for a constant with 'Sendable' type", just remove the annotation (and any associated SAFETY comment). Similarly, periodically audit other `nonisolated(unsafe)` markers — framework types pick up `Sendable` conformance silently over OS versions.

**Pattern 4 — Deprecated `String(cString: [CChar])` with C buffers**  
`String(cString:)` on `[CChar]` (and `[UInt8]`) arrays is deprecated in Swift 6. The correct replacement for `inet_ntop`/`getnameinfo`/similar C APIs that write null-terminated UTF-8 into a `[CChar]` buffer:
```swift
// Deprecated
let s = String(cString: buffer)
// ✅ Correct
let s = String(decoding: buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
```
The `.prefix(while:)` trims the null terminator; `.map { UInt8(bitPattern:) }` reinterprets `CChar` (signed) as `UInt8` (unsigned) for the `UTF8.self` decoder.

**Consequences:**
- All new C-interop code should apply these patterns at write time, not as post-hoc fixes
- `nonisolated(unsafe)` should be reviewed on every new OS SDK bump — types gain `Sendable` without warning
- The `String(decoding:as:)` pattern is slightly more verbose but correct and warning-free

---

## ADR-020: Apple Shortcuts URL scheme + App Group as primary Wi-Fi RSSI acquisition on iOS
**Date:** 2026-04-04
**Status:** Active
**Decision:** Use the Shortcuts "Get Network Details" action (iOS 17+), invoked via URL scheme from the app and returning data through an App Group shared `UserDefaults` container, as the primary method for reading Wi-Fi signal metrics on iOS. `NEHotspotNetwork.fetchCurrent()` serves as a degraded fallback providing SSID and BSSID only.

**Context:** iOS exposes no public API for reading Wi-Fi RSSI in dBm. `NEHotspotNetwork.signalStrength` returns `0.0` for apps without the Wi-Fi Information entitlement, and the underlying chipset data (RSSI, noise floor, channel, TX/RX rate) is simply not surfaced. The Shortcuts "Get Network Details" action returns real chipset-level data on iOS 17+ and is App Store-safe, validated by the nOversight app. Four alternatives were rejected: `AppIntents` runs in the wrong direction (system calls the app, not vice versa); `NEHotspotHelper` requires a restricted carrier entitlement unavailable to consumer apps; private APIs risk App Store rejection; Shortcuts Automation triggers require explicit user confirmation on every execution.

**Consequences:**
- ~1.5-2.5s measurement latency per reading due to the URL scheme round-trip through the Shortcuts app
- One-time user setup required: install a companion Shortcut that writes results to the shared App Group container
- Brief Shortcuts app flash is visible during each measurement; cannot be suppressed
- iOS heatmap supports 7 of 8 visualization types — Channel Overlap is unavailable because it requires scanning neighboring BSSIDs, which this approach does not provide
- `NEHotspotNetwork.fetchCurrent()` fallback activates automatically when the companion Shortcut is not installed or the App Group read times out

---

## ADR-021: Typed `ScanPhaseID` and deletion of the `ScanStrategy` surface
**Date:** 2026-09-18
**Status:** Active
**Decision:** Delete the `ScanStrategy` enum and the API built on it, and replace NetworkScanKit's stringly-typed phase identity with a `ScanPhaseID` struct (`RawRepresentable`, `Hashable`, `Sendable`, `ExpressibleByStringLiteral`) exposing static members for the six built-in phases (`.arp`, `.bonjour`, `.tcpProbe`, `.ssdp`, `.icmpLatency`, `.reverseDNS`).

**Context:** The 2026-09-18 architecture review (card 7, epic #273, issue #280, PR #286) found `ScanStrategy` had no production callers: `DeviceDiscoveryService` built its own pipeline inline with `ScanPipeline(steps:)`, and the `.remote` strategy was never constructed anywhere. Its only coverage was `ScanStrategyCoverageTests.swift`, which tested dead code and made the surface look load-bearing. Separately, `ScanPhase.id` was a bare `String` that `ScanEngine` handed to a progress callback and Core matched with `ScanDisplayPhase(rawValue:)` — a stringly-typed coupling across a package boundary where a typo produced no compiler error and silently stopped updating the scan-phase UI. A struct was chosen over an enum so platform targets and test fixtures can define their own phase identifiers without extending a closed set; `ExpressibleByStringLiteral` keeps existing string-literal fixture phases compiling unchanged.

**Consequences:**
- Removed public API (breaking for any out-of-tree consumer; acceptable because the package is local to this monorepo — see ADR-004, ADR-017): `ScanStrategy`, `ScanContext.scanStrategy` and its init parameter, `ScanPipeline.forStrategy(_:bonjourServiceProvider:bonjourStopProvider:)`, and `ScanEngine.scan(context:bonjourServiceProvider:bonjourStopProvider:onProgress:)`
- `ScanPhase.id` is now `ScanPhaseID`; `ScanEngine.scan(pipeline:context:onProgress:)` reports `(Double, ScanPhaseID)` instead of `(Double, String)` — it passes `phase.id`, not `phase.displayName`, so `displayName` is now logging-only
- `ScanDisplayPhase.init?(phaseID:)` (NetMonitorCore) maps the six built-ins; an unrecognized ID returns `nil` and leaves the displayed phase unchanged rather than falling back to a wrong one
- `ScanProgressCoalescer` deliberately keeps its `String` parameter; callers pass `phaseID.rawValue`
- `DeviceDiscoveryService` now calls `ScanPipeline.standard(bonjourServiceProvider:bonjourStopProvider:)` instead of duplicating the pipeline inline, so both platforms share one definition (macOS joined this in #279)
- `ScanStrategyCoverageTests.swift` deleted; `ScanContextTests`, `ScanEngineCoverageTests`, `ScanEngineTests`, `ScanPipelineTests`, and `ScanPipelineCoverageTests` updated. Net −436 lines
- **Leftover:** `NetworkScanProfile` still lives in `Packages/NetworkScanKit/Sources/NetworkScanKit/ScanStrategy.swift`, which is now its only occupant — the filename no longer describes its contents. It has no production callers and no test coverage (its tests died with `ScanStrategyCoverageTests`). Flagged in `Packages/NetworkScanKit/Tests/NetworkScanKitTests/AGENTS.md`; delete or relocate it when something needs that area

---

## ADR-022: Ranked identity sources with stored provenance
**Date:** 2026-11-21
**Status:** Accepted (implementation: epic #460, #461, #462)
**Decision:** A device's maker, model and friendly name are each resolved by ranking the identity source that produced them, not by the order sources arrive in. On every merge (inside a scan, across scans, between the Mac companion and iOS), a higher-ranked value wins and an equal rank lets the newer value win. The saved device stores the winning value **and its source** (`modelSource`, `makerSource`, `friendlyNameSource`; macOS SchemaV3). Rankings:
- Model: Bonjour TXT > UniFi (discovery reply or controller) > UPnP description > hostname guess
- Maker: the device's own announcement (UPnP manufacturer, UniFi, Bonjour) > MAC-prefix maker (including the companion's `vendor`) > hostname guess
- Friendly name: UniFi > UPnP
- The user's custom name is never ranked; it always wins. `vendor` holds only the MAC-prefix maker.

**Context:** By 2.2.2, "who wins" lived in at least six places with different rules. The accumulator kept the first value seen (phase order decided precedence), with a Bonjour-model override. The macOS row update kept the last value seen, after `source` had been dropped. iOS detail, `AlertRuleStore` and `vendorOrManufacturer` disagreed on whether the MAC prefix or the device's announcement names the maker. #439's hostname guesses only worked because two platform-specific code paths ran them last. A stored Bonjour model flipped to a UPnP model on any scan where Bonjour was silent (#443). The MAC prefix names whoever made the network chip (Espressif, Murata) rather than the brand on a speaker or plug, so the device's own announcement ranks above it. This reverses the earlier `vendorOrManufacturer` order.

**Alternatives rejected:**
- Store every source's raw value per field: it would allow re-ranking without re-scanning, but needs many more columns and every view would still have to resolve the values.
- Store nothing and only let Bonjour overwrite: no schema change, but it can't tell a UPnP model from a hostname guess or a UniFi model.

**Consequences:**
- macOS SchemaV3, with a migration that rebuilds `vendor` from the MAC prefix. iOS adds the same optional attributes, and the `DiscoveredDevice` cache carries the sources.
- A missing source counts as the lowest rank, so the first scan after upgrading replaces pre-V3 values once.
- Source order in `ScanPipeline` no longer affects identity; `HostnameIdentityPhase` is an ordinary step.
- A new identity source is one ranked case plus a phase. Adding a field means adding its value and source together.
- The companion protocol carries each identity value's source (#427).

**As built (#462, 2026-11-22):**
- `manufacturer` holds the announced or guessed maker with `makerSource`. `vendor` stays a separate MAC-prefix maker. The shown maker (`maker`) is whichever of the two ranks higher.
- The V2 → V3 migration keeps a `vendor` that names the same company as the MAC prefix ("Apple" for "Apple, Inc."). A maker it displaces moves into an empty `manufacturer` with no source, so a device without a readable MAC keeps a maker. iOS has no rebuild: its store gains the optional attributes by lightweight migration.
- `HostnameIdentityPhase` is the last step of `ScanPipeline.standard`. Its DNS lookup is opt-in (`identityLookUpName`): iOS opts in and macOS reads names only, as before. iOS also runs the UniFi inventory and a names-only hostname step after the Mac companion merge, for the devices and names the companion adds.
- Until #427, the companion feed sends the shown maker in its `vendor` field, as 2.2.x did, and iOS ranks it as a MAC-prefix maker.
- **Amended 2026-11-22 (Blake):** a MAC prefix registered to a network-chip maker (Espressif, Texas Instruments, Murata, Realtek and similar; `DeviceIdentity.chipMakers`) names the chip, not the device. Any other maker beats it, even a hostname guess, and a guess may name such a device (`knownMakerForGuessing`). A Lutron bridge with a Texas Instruments chip shows Lutron. Every other MAC prefix still outranks a guess.
- The device match compares the hostname, else the friendly name, because friendly names no longer go into `hostname`.
- iOS device detail finds its saved row by device match among the rows of the device's network (#463). A row saved before that is adopted by the first network that opens it.

**Amended 2026-11-22 (#449): model suggestions and user confirmation.**
- Two more identity sources. `modelSuggestion` is the on-device model's answer from a device's evidence (names, services, ports, MAC-prefix maker, non-suggested maker and model). It ranks −1 for every field, below a value without a source (0), so it only fills a field nothing else has, and any later value replaces it. `userConfirmed` is a suggestion the user accepted: it ranks 10 for maker and model, above every other source, and −1 for friendly name (it never names a device).
- A suggested maker beats a chip-maker MAC prefix (any maker does); every other MAC prefix beats it. Hostname guesses ignore suggested values (`knownMakerForGuessing`, `withoutSuggestions`), so a suggestion never stops a guess.
- A suggested device type is never written to `deviceType` until the user accepts it. It lives in a side store (`DeviceSuggestionStore`, UserDefaults, keyed by `LocalDevice.id`) with the evidence fingerprint and a dismissed flag, and is shown only while the type is unknown. The fingerprint stops the model being asked again while the evidence is unchanged; a low-confidence or empty answer is stored as "asked, nothing to show".
- Alert rules and the companion feed use the maker excluding suggestions (`makerExcludingSuggestions`); display, ⌘K search and exports use the shown maker.
- macOS suggests after every completed scan for the network's devices. iOS suggests when device detail opens, the only place a device has a stable `LocalDevice.id`; iOS lists show no badge.
- Sources are stored as strings, so neither case needs a schema change.

---

*To add a new ADR: append with the next number, include date, status, decision, context, and consequences. Reference the GitHub issue if applicable.*
