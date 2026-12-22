# App Review notes (2.3.1)

Paste into App Review Information for each app.

## NetMonitor (iOS)
- Pairing with a Mac is optional. It needs a Mac running NetMonitor Pro on the same local network. In NetMonitor Pro, open Settings › Companion and click Pair iPhone…; on the iPhone, open Settings › Connect to Mac and scan the QR code or type the code, then confirm the comparison code on the Mac. All other features work without a Mac.
- The assistant features (explanations, plain-language questions, typed alert rules, summaries, modem status lights) need iOS 27 with Apple Intelligence, or for some of them a paired Mac that has it. The model runs on device (or on the paired Mac over the local network). On other systems these features are unavailable.
- Camera: used for AR room scanning (floor plans for Wi-Fi surveys), reading a device label (Scan Label on a device's details) and reading a modem's status lights. Photos are processed on the device.
- Local network permission is required for discovery.

## NetMonitor Pro (macOS)
- Pairing an iPhone is optional and needs NetMonitor on an iPhone on the same local network.
- The assistant features need macOS 27 with Apple Intelligence.

## Could change App Privacy answers or the age rating (for the lead to check in ASC)

| Item | What leaves the device | Evidence |
|---|---|---|
| Sentry (linked in both apps) | Nothing in a store build: `ObservabilityService.configure` only starts with a DSN from the `SENTRY_DSN` environment variable, and no build setting or Info.plist provides one. **Check the archive still has none.** | `NetMonitor-iOS/App/NetmonitorApp.swift:231` (`dsn: nil`), `NetMonitor-macOS/App/NetMonitorApp.swift:163-171`, `Packages/NetMonitorCore/Sources/NetMonitorCore/Services/ObservabilityService.swift:33` |
| check-host.net | Traceroute target, when a local trace isn't possible | `Services/TracerouteService.swift:260` |
| Globalping (`api.globalping.io`) | World Ping target | `Services/WorldPingService.swift:19` |
| ip-api.com, **plain HTTP** | IP addresses being geolocated (Geo Trace hops) | `Services/GeoLocationService.swift:10` |
| ipify, ipapi.co, ipinfo.io | The public IP address (ISP lookup) | `NetMonitor-iOS/Platform/PublicIPService.swift:51`, `NetMonitor-macOS/Platform/ISPLookupService.swift:38` |
| rdap.org and port-43 WHOIS | The queried domain or IP | `Services/WHOISService.swift:96` |
| Cloudflare, Vultr, OVH | Speed test traffic | `Models/ToolModels.swift:372`, `Services/SpeedTestService.swift` |
| api.macvendors.com | The first 6 hex digits of a MAC (maker prefix), when the offline table has no maker | `Services/MACVendorLookupService.swift:258-265` |
| Camera / photos | Nothing: OCR (Vision) and the model run on device | `Insight/LabelServices.swift`, `NSCameraUsageDescription` in `project.yml` |
| In-app web browser (iOS) | Whatever page the user opens. This is the item that can affect the age rating (unrestricted web access); it isn't new in this release | `NetMonitor-iOS/Views/Tools/WebBrowserToolView.swift` |

`Services/…`, `Models/…` and `Insight/…` paths are under `Packages/NetMonitorCore/Sources/NetMonitorCore/`. No `PrivacyInfo.xcprivacy` was found in either app; watch for ITMS-91053 after upload.
