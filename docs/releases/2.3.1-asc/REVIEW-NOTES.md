# App Review notes (2.3.1)

Paste into App Review Information for each app. These notes fit a build that contains the #1083, #1086 and #992 fixes.

## NetMonitor (iOS)
- Pairing with a Mac is optional. It needs a Mac running NetMonitor Pro on the same local network. In NetMonitor Pro, open Settings › Companion and click Pair iPhone…; on the iPhone or iPad, open Settings › Connect to Mac and scan the QR code or type the code. Compare the code on both screens, tap They Match on the iPhone or iPad, and click Pair on the Mac. The standalone tools on iPhone and iPad work without pairing.
- The assistant features (explanations, plain-language questions, typed alert rules, summaries, modem status lights) need iOS 27 with Apple Intelligence, or for some of them a paired Mac that has it. The model runs on device (or on the paired Mac over the local network). When neither device can provide the required model capability, model-generated options are hidden or replaced with standard controls or wording. Reading modem lights requires a compatible iPhone model with on-device image input.
- Camera: used for AR room scanning (floor plans for Wi-Fi surveys), reading a device label (Scan Label on a device's details) and reading a modem's status lights. Photos are processed on the device.
- Local network permission is required for discovery.

## NetMonitor Pro (macOS)
- Pairing is optional and needs NetMonitor on an iPhone or iPad on the same local network.
- The assistant features need macOS 27 with Apple Intelligence.

## Could change App Privacy answers or the age rating (for the lead to check in ASC)

| Item | What leaves the device | Evidence |
|---|---|---|
| Sentry (linked in both apps) | Neither app starts Sentry unless its launch environment has a nonempty SENTRY_DSN; the Release configuration supplies none. If enabled, Sentry sends crash reports, release-health sessions and sampled performance traces. | `NetMonitor-iOS/App/NetmonitorApp.swift:226-234`, `NetMonitor-macOS/App/NetMonitorApp.swift:164-172`, `Packages/NetMonitorCore/Sources/NetMonitorCore/Services/ObservabilityService.swift:32-50` |
| check-host.net | Traceroute target, when this device can't run the trace itself or the target answers the first probe. Never when the target has a private IPv4 address | `Services/TracerouteService.swift:311` (request), `:130` (check) |
| Globalping (`api.globalping.io`) | World Ping target | `Services/WorldPingService.swift:19` |
| ipify | The request itself; ipify answers with the public IP address it came from | `NetMonitor-iOS/Platform/PublicIPService.swift:57`, `NetMonitor-macOS/Platform/PublicIPLookupService.swift:40` |
| rdap.org and port-43 WHOIS | The queried domain or IP | `Services/WHOISService.swift:96` |
| Cloudflare, Vultr, OVH | Speed test traffic | `Models/ToolModels.swift:372`, `Services/SpeedTestService.swift` |
| Camera / photos | Nothing: OCR (Vision) and the model run on device | `Insight/LabelServices.swift`, `NSCameraUsageDescription` in `project.yml` |
| In-app web browser (iOS) | Whatever page the user opens. This is the item that can affect the age rating (unrestricted web access); it isn't new in this release | `NetMonitor-iOS/Views/Tools/WebBrowserToolView.swift` |

The port-43 WHOIS fallback is unencrypted. Optional local tools can use router HTTP endpoints. Apple handles map content and the StoreKit rating prompt. Monitoring and diagnostic tools contact their configured or selected targets.

`Services/…`, `Models/…` and `Insight/…` paths are under `Packages/NetMonitorCore/Sources/NetMonitorCore/`. No first-party privacy manifest is tracked at this head. Inspect the archived apps and bundled dependencies for their manifests.
