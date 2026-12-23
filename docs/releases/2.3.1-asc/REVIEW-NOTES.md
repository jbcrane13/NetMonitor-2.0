# App Review notes (2.3.1)

Paste into App Review Information for each app.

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
| Sentry (linked in both apps) | Neither app starts Sentry unless its launch environment has a nonempty SENTRY_DSN; the Release configuration supplies none. If enabled, Sentry sends crash reports, release-health sessions and sampled performance traces. | `NetMonitor-iOS/App/NetmonitorApp.swift:226-234`, `NetMonitor-macOS/App/NetMonitorApp.swift:163-171`, `Packages/NetMonitorCore/Sources/NetMonitorCore/Services/ObservabilityService.swift:32-50` |
| check-host.net | Traceroute target, when a local trace isn't possible | `Services/TracerouteService.swift:260` |
| Globalping (`api.globalping.io`) | World Ping target | `Services/WorldPingService.swift:19` |
| ip-api.com, **plain HTTP** | IP addresses being geolocated (Geo Trace hops) | `Services/GeoLocationService.swift:10` |
| ipify, ipapi.co, ipinfo.io | The public IP address (ISP lookup) | `NetMonitor-iOS/Platform/PublicIPService.swift:51`, `NetMonitor-macOS/Platform/ISPLookupService.swift:38` |
| rdap.org and port-43 WHOIS | The queried domain or IP | `Services/WHOISService.swift:96` |
| Cloudflare, Vultr, OVH | Speed test traffic | `Models/ToolModels.swift:372`, `Services/SpeedTestService.swift` |
| api.macvendors.com | The first 6 hex digits of a MAC (maker prefix), when the offline table has no maker | `Services/MACVendorLookupService.swift:258-265` |
| Camera / photos | Nothing: OCR (Vision) and the model run on device | `Insight/LabelServices.swift`, `NSCameraUsageDescription` in `project.yml` |
| In-app web browser (iOS) | Whatever page the user opens. This is the item that can affect the age rating (unrestricted web access); it isn't new in this release | `NetMonitor-iOS/Views/Tools/WebBrowserToolView.swift` |

Geo Trace sends hop IP addresses over plain HTTP. The port-43 WHOIS fallback is unencrypted. Optional local tools can use router HTTP endpoints. Apple handles map content and the StoreKit rating prompt. Monitoring and diagnostic tools contact their configured or selected targets.

`Services/…`, `Models/…` and `Insight/…` paths are under `Packages/NetMonitorCore/Sources/NetMonitorCore/`. No first-party privacy manifest is tracked at this head. Inspect the archived apps and bundled dependencies for their manifests.
