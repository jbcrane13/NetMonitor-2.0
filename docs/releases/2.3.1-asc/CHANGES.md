# 2.3.1 listing changes (English)

`promotionalText` and `keywords` don't change for either app. Every locale gets the same change as en-US. Mac description blocks are numbered from 0, split on blank lines. Generated from the live snapshot and `ios.json` / `macos.json`.

The release code is `5995c800`; the inventory is `git log d54748e1..5995c800`, not a moving `origin/main`.

**#1083, #1086 and #992 (2026-12-29):** Geo Trace is hidden in both apps, only the public IP address is looked up, and makers come from the bundled list. In every locale, both What's New texts say so and the Mac description no longer names Geo Trace, ISP details, ISP lookup or maker lookup. This text fits only a build that contains all three fixes. It does not fit the builds attached in App Store Connect on that date (iOS 28, macOS 1797794577).

## NetMonitor (iOS)

| Field / part | Old | New |
|---|---|---|
| whatsNew | We’ve updated the App Store listing to better reflect the network tools available on iPhone and iPad. | • Pair with NetMonitor Pro on your Mac by QR code or typed code. The link is now encrypted. Only paired iPhones and iPads can use companion features. If you used the Mac link before, update both apps and pair again.<br>• Your iPhone or iPad now shows the devices your paired Mac has found.<br>• New Troubleshoot tool: pick a problem and NetMonitor checks your connection step by step and tells you what to try next.<br>• Scan a device's label with the camera to read its serial number and MAC address, then review what was found.<br>• A device with several connections, such as Wi-Fi and Ethernet, can be grouped as one device.<br>• Timeline has Today, 7 Days, 30 Days and All filters, and the dashboard charts your health score over time.<br>• Devices show Online, Offline or Not checked recently, and a saved device goes offline after at least three missed scans and 15 minutes without being seen. NetMonitor also does a better job of keeping each network's saved devices separate.<br>• Geo Trace is unavailable in this version. Traceroute still lists each hop, with times for the hops that answer.<br>• The dashboard no longer shows your internet provider's name. Your public IP address is still there.<br>• Fixes: ping replies show their real TTL, tapping a device on the Network Map or in scan results opens its details or says why it can't, and SSL Monitor shows the certificate issuer.<br>• With iOS 27 and Apple Intelligence: ask questions about your network in plain words, describe a problem to Troubleshoot, get explanations of tool results, type alert rules in plain English, get maker and model suggestions from a device label, read a modem's status lights from a photo on devices that support on-device image recognition, and see short summaries on the dashboard and in PDF reports, and clearer wording in supported alerts. With your permission, a paired Mac with Apple Intelligence can help with explanations, summaries, typed rules and problem descriptions when the model on the iPhone or iPad is unavailable. |
| description: added paragraph 1 | (none) | Not sure what's wrong? Troubleshoot checks your connection step by step and tells you what it found. Use the camera to read and review a device label’s serial number and MAC address. Pair with NetMonitor Pro over an encrypted link to see devices your Mac has found. |
| description: added paragraph 2 | (none) | With iOS 27 and Apple Intelligence, you can also ask questions about your network in plain words and get plain-language explanations of tool results. These run on your device or, for explanations, on a paired Mac with Apple Intelligence if you allow it. |

## NetMonitor Pro (macOS)

| Field / part | Old | New |
|---|---|---|
| whatsNew | • Security improvements.<br>• UniFi device lookup now uses a controller you enroll in Settings › Network. A key saved in an earlier version is paused until you enroll or remove it. | • Pair your iPhone or iPad with NetMonitor Pro by QR code or typed code. The link is now encrypted. Only paired iPhones and iPads can use companion features. If you used the Mac link before, update both apps and pair again.<br>• Your iPhone or iPad can show the devices your Mac has found.<br>• New Troubleshoot tool: pick a problem and NetMonitor Pro checks your connection step by step and tells you what to try next.<br>• New Security Readout: your devices' risky open ports, ranked, with a plain fix for each.<br>• Timeline is now in Tools, with Today, 7 Days, 30 Days and All filters, and the dashboard charts your health score over time.<br>• A device with several connections, such as Wi-Fi and Ethernet, can be grouped as one device.<br>• Completed scans update saved devices, and a saved device goes offline after at least three missed scans and 15 minutes without being seen. NetMonitor Pro does a better job of keeping each network's devices separate, and ports found closed in a scan disappear from device details.<br>• Geo Trace is unavailable in this version. Traceroute still lists each hop, with times for the hops that answer.<br>• The dashboard no longer shows your internet provider's name or approximate location. Your public IP address is still there.<br>• Fixes: ping replies show their real TTL, a tool's Close button returns to the Tools grid, survey files open as surveys, Add to Targets starts checking the new target right away, View Details opens the related device or monitoring dashboard, and the sidebar has stronger contrast in light mode.<br>• With macOS 27 and Apple Intelligence: ask questions about your network in plain words, describe a problem to Troubleshoot, get explanations of tool results, type alert rules in plain English, and see short summaries on the dashboard and clearer wording in supported alerts. With permission on your paired iPhone or iPad, your Mac can answer supported requests when the model on the iPhone or iPad is unavailable. Change the default-on setting in Settings › Companion. |
| description: block 0 | 10 professional network tools. Zero cloud. Zero ads. Zero subscriptions. Everything runs locally on your Mac. | More than 15 network tools. No accounts. No ads. No subscriptions. Your device list and history are stored on your Mac. |
| description: block 1 | NetMonitor is a complete network monitoring and diagnostics toolkit built for macOS. Scan your network, discover every connected device, trace routes across the globe, and diagnose issues in seconds — all without creating an account or sending a single byte off your machine. | NetMonitor is a network monitoring and diagnostics toolkit built for macOS. Scan your network for devices, trace routes to remote hosts, and diagnose connection issues without creating an account. |
| description: block 3 | • Network admins — Monitor infrastructure and catch rogue devices<br>• Developers — Debug connectivity, inspect DNS, scan ports<br>• Homelab enthusiasts — Map your entire network and track every device | • Network admins — Monitor infrastructure and see newly detected devices<br>• Developers — Debug connectivity, inspect DNS, scan ports<br>• Homelab enthusiasts — Scan your network and track devices NetMonitor finds |
| description: block 5 | See your entire network at a glance. A live health score grades your connection quality in real time, combining latency, packet loss, and DNS responsiveness into a single number. Monitor gateway reachability, public IP, ISP details, and live connection events — all in one view. | See your network's status at a glance. A health score combines available readings such as latency and packet loss. See gateway reachability and public IP on the dashboard, and review connection events in Timeline. |
| description: block 7 | Find devices other apps miss. NetMonitor's multi-phase scanning engine uses ARP, Bonjour, TCP probes, and reverse DNS to build a complete picture of your network. See IP and MAC addresses, vendor names, open ports, running services, and connection history for every device. | NetMonitor scans using ARP where available, Bonjour, and TCP probes, and uses reverse DNS to look up names. See available IP addresses, names, open ports, advertised services, and device history. NetMonitor shows MAC addresses and vendor names when it can identify them. |
| description: block 8 | 10 BUILT-IN DIAGNOSTIC TOOLS | BUILT-IN TOOLS |
| description: block 9 | • Ping — ICMP with TCP fallback, live latency graphs, and packet statistics<br>• Traceroute — Hop-by-hop path analysis with timing<br>• GeoTrace — Visual traceroute plotted on a world map<br>• World Ping — Test reachability from 20+ global nodes simultaneously<br>• Port Scanner — TCP scanning with preset and custom port ranges<br>• DNS Lookup — Query A, AAAA, MX, NS, TXT, and CNAME records<br>• Speed Test — Download and upload throughput with peak speed and jitter tracking<br>• WiFi Heatmap — Walk-around signal survey with floorplan overlay<br>• WHOIS — Domain registration and ownership lookup<br>• Bonjour Browser — Discover mDNS services on your network | • Ping — ICMP with TCP fallback, live latency graphs, and packet statistics<br>• Traceroute — Hop-by-hop path analysis with timing<br>• World Ping — Test reachability from up to 20 global probes<br>• Port Scanner — TCP scanning with preset and custom port ranges<br>• DNS Lookup — Query A, AAAA, MX, NS, TXT, and CNAME records<br>• Speed Test — Download and upload throughput with peak speed and jitter tracking<br>• WiFi Heatmap — Walk-around signal survey with floorplan overlay<br>• WHOIS — Domain registration lookup with available registrant details<br>• Bonjour Browser — Discover mDNS services on your network<br>• Troubleshoot, Security Readout, SSL Monitor, Subnet Calculator, Wake on LAN, Timeline |
| description: block 11 | Import a floorplan or use freeform mode, then walk around to map signal strength across your space. Identify dead zones and optimize access point placement with real data instead of guesswork. | Import and calibrate a floor plan, then take readings around your space to map signal strength. Identify dead zones and optimize access point placement with real data instead of guesswork. |
| description: block 12 | GEOTRACE | (removed: Geo Trace is hidden, #1083) |
| description: block 13 | See the physical path your traffic takes. GeoTrace plots each hop on a satellite map so you can visualize routing across cities, countries, and continents. | (removed, #1083) |
| description: block 14 | IPHONE COMPANION | IPHONE/IPAD COMPANION |
| description: block 15 | Connect to NetMonitor on your iPhone over your local network via Bonjour. Synchronize devices, run remote diagnostics, and monitor your network from either platform. No cloud relay — communication stays on your LAN. | Pair NetMonitor on your iPhone or iPad with a QR code or typed code. The link is encrypted over your local network, without a cloud relay. A paired iPhone or iPad can show devices your Mac has found. |
| description: block 17 | Every scan, device change, and network event is logged. Scroll back through your network history to spot patterns, track when devices appeared or disappeared, and review past diagnostics. | Timeline records completed scans, detected device changes, and connection events. Scroll back to see when devices appeared or disappeared. |
| description: block 18 | No data ever leaves your device. No analytics. No tracking. Just tools that work. | No account. No ads. Your device list and history are stored on your Mac. World Ping, traceroute fallback, WHOIS, Speed Test, and public IP lookup use online services. Diagnostics can also contact the hosts you check. |

## Evidence for each feature claim

Paths are at `5995c800`. "Core" is `Packages/NetMonitorCore/Sources/NetMonitorCore`. "OS 27" means iOS/macOS 27 with Apple Intelligence.

| Claim | Who can use it | Evidence |
|---|---|---|
| Pairing by QR or typed code, encrypted, only paired iPhones and iPads use companion features | All | Core `CompanionAuth/`; `NetMonitor-iOS/Views/Settings/MacPairingView.swift`; #605 |
| iPhone shows the Mac's devices | Paired | #624 |
| Troubleshoot: pick a problem | All, both apps | `*/Views/Tools/TroubleshootToolView.swift`; #565 |
| Describe a problem | OS 27, or iPhone with a paired Mac that has it | Core `ViewModels/TroubleshootState.swift` (`canDescribe`); Core `Insight/RoutedModelFeatures.swift`; #632 |
| Scan Label reads serial and MAC, user reviews | All iPhones | Core `Insight/LabelReader.swift` (`LabelTextScanner.fields`); `NetMonitor-iOS/Views/DeviceDetail/LabelCaptureView.swift`; #560 |
| Scan Label suggests maker and model | OS 27 | Core `Insight/LabelServices.swift` (`makeExtractor`) |
| Grouping a device's connections | All | #615, #619 |
| Timeline Today / 7 Days / 30 Days / All; in Tools on the Mac | All | Core `Models/TimelineRange.swift`; `NetMonitor-macOS/Views/ToolsView.swift`; #527 |
| Health score chart | All | #521 |
| Online / Offline / Not checked recently; offline after at least three missed scans and 15 minutes unseen | All | Core `Services/PresenceFreshness.swift`; `DeviceGracePolicy`; #589, #601, #608 |
| Keeps each network's devices better separated (deliberately not "never mixes") | All; limits in #645 | #633, #645 |
| Ping TTL; device details from Map and scan results; SSL issuer | All | #748; #737, #741; #534 |
| Security Readout | Mac | `NetMonitor-macOS/Views/Tools/SecurityReadoutView.swift`; #550 |
| Closed ports disappear | All | #672 |
| Mac fixes: Close, survey files, new targets, View Details, light sidebar | Mac | #616; #678; #678; #482; #536, #678 |
| Explanations on traceroute, WHOIS, DNS, speed test, SSL, port scan and the health checklist (not every tool) | OS 27 | `NetMonitor-macOS/Views/Tools/ToolSheetContainer.swift` (`ToolInsightStrip`), `NetMonitor-iOS/Views/Insight/ToolInsightCard.swift`; #480 |
| Mac alerts worded by the model (target down, recovered, latency, new device) | OS 27 | `NetMonitor-macOS/Platform/MacAlertNotifier.swift`; #497 |
| Ask, typed alert rules, summaries | OS 27 | Core `Insight/AskModel.swift`; #480, #502, #525, #562, #580, #627 |
| Summaries in reports (iOS copy only) | OS 27 | `NetMonitor-iOS/Platform/PDFReportGenerator.swift`; #495. The Mac has no equivalent full-network PDF summary (its Wi-Fi survey PDF export is separate), so its copy leaves reports out |
| Modem lights from a photo (iOS) | OS 27 | `NetMonitor-iOS/Views/Tools/ModemLightsView.swift`; #626 |
| Paired Mac helps an iPhone without the model; Mac setting on by default | OS 27 Mac | `NetMonitor-macOS/Platform/CompanionMessageHandler.swift` ("on when unset"); Core `Insight/MacInsightConsent.swift`; #623, #642 |
| "More than 15 network tools" | All | Mac `ToolsView.swift` lists 17 tools, plus Ask on OS 27 |
| "No accounts / ads / subscriptions" | All | No account system, ad SDK or app purchase flow in the source |
| "Device list and history are stored on your Mac" | All | SwiftData store and the event file; the vendor lookup sends only the MAC prefix |

## Left out of What's New

The Heatmap advisor (#551) and device identity suggestions (#496) get no bullet of their own in this release.

## Why the Mac description changed

- False or misleading live claims removed: "Zero cloud", "Everything runs locally", "without ... sending a single byte off your machine", "No data ever leaves your device". The tools listed in `REVIEW-NOTES.md` contact online services.
- The health-score paragraph no longer names DNS response time, which the live listing also claims: the Mac never measures it for the score (`NetworkHealthScoreView.swift`, `dnsResponseMs: nil`).
- "10 professional network tools" undercounts the build.
- Removed as unsupported: "No tracking", "No analytics", "Find devices other apps miss", "complete picture", "20+" global nodes (up to 20 are requested), the satellite map, freeform heatmapping on the Mac, running remote diagnostics from either platform, and "every device".
- Every live section stays. To fit 4000 characters in every locale, the new tools are one line of names, the grouping sentence is left out of Device Discovery, and the assistant features are described in What's New only (with a paragraph of their own, fr-CA ran to 4831). Longest is now 3513.
- Tool names and UI labels stay in English: the apps have no string catalogs.
- Port Forwards is not added to the description: not verified in a running Mac build.

## #718 and #719: known issues, no claim

Neither is in any JSON. Both are under "Known issues" in `../2.3.1.md`.

- #718 (iOS): 2.3.1 ships without the fix (Blake's decision). No release copy says the app scans by itself at launch, on return or on opening the Map.
- #719 is open. No release copy or PR may say it is fixed. #727 may be mentioned only as "may help, unverified on a device"; the store copy doesn't mention it.

## Internal check before submission (not reviewer text)

Verify the signed archive and its launch configuration supply no `SENTRY_DSN` (test item 10 covers it). The source tree supplies none, but the archive wasn't inspected for this copy.

## Translation notes

Translations are machine-written and not reviewed by native speakers. es-MX and fr-CA are close to es-ES and fr-FR; the rewritten sentences in en-AU, en-GB and en-CA are the en-US ones, with "optimise" as their live listings spell it.
