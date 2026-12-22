# 2.3.1 listing changes (English)

`promotionalText` and `keywords` don't change for either app. Every locale gets the same structural change as en-US. Generated from the live snapshot and `ios.json` / `macos.json`.

The release code is `5995c800`; the inventory is `git log d54748e1..5995c800`, not a moving `origin/main`.

## NetMonitor (iOS)

| Field / part | Old | New |
|---|---|---|
| whatsNew | We’ve updated the App Store listing to better reflect the network tools available on iPhone and iPad. | • Pair with NetMonitor Pro on your Mac by QR code or typed code. The link is now encrypted, and only a paired iPhone can connect. Update both apps and pair again.<br>• Your iPhone now shows the devices your paired Mac has found.<br>• New Troubleshoot tool: pick a problem and NetMonitor checks your connection step by step and tells you what to try next.<br>• Scan a device's label with the camera to fill in its serial number and MAC address.<br>• A device with several connections, such as Wi-Fi and Ethernet, can be grouped as one device.<br>• Timeline has Today, 7 Days, 30 Days and All filters, and the dashboard charts your health score over time.<br>• Devices show Online, Offline or Not checked recently, and a device goes offline only after it has missed several scans. NetMonitor also does a better job of keeping each network's saved devices separate.<br>• Fixes: ping replies show their real TTL, tapping a device on the Network Map or in scan results opens its details or says why it can't, and SSL Monitor shows the certificate issuer.<br>• With iOS 27 and Apple Intelligence: ask questions about your network in plain words, describe a problem to Troubleshoot, get an explanation under each tool result, type alert rules in plain English, fill in a label's maker and model, read a modem's status lights from a photo, and see short summaries on the dashboard, in reports and in alerts. Without it, a paired Mac that has it can help with explanations, summaries, typed rules and problem descriptions. |
| description: added paragraph 1 | (none) | Not sure what's wrong? Troubleshoot checks your connection step by step and tells you what it found. Scan a device's label with the camera to capture its serial number and MAC address, and pair with NetMonitor Pro on your Mac over an encrypted link to see the devices it has found. |
| description: added paragraph 2 | (none) | With iOS 27 and Apple Intelligence, you can also ask questions about your network in plain words and get plain-language explanations of tool results. These run on your device. |

## NetMonitor Pro (macOS)

| Field / part | Old | New |
|---|---|---|
| whatsNew | • Security improvements.<br>• UniFi device lookup now uses a controller you enroll in Settings › Network. A key saved in an earlier version is paused until you enroll or remove it. | • Pair your iPhone with NetMonitor Pro by QR code or typed code. The link is now encrypted, and only a paired iPhone can connect. Update both apps and pair again.<br>• Your iPhone can show the devices your Mac has found.<br>• New Troubleshoot tool: pick a problem and NetMonitor Pro checks your connection step by step and tells you what to try next.<br>• New Security Readout: your devices' risky open ports, ranked, with a plain fix for each.<br>• Timeline is now in Tools, with Today, 7 Days, 30 Days and All filters, and the dashboard charts your health score over time.<br>• A device with several connections, such as Wi-Fi and Ethernet, can be grouped as one device.<br>• Saved devices are updated after every scan and go offline only after several missed scans. NetMonitor Pro does a better job of keeping each network's devices separate, and ports a device has closed disappear from its details.<br>• Fixes: ping replies show their real TTL, a tool's Close button returns to the Tools grid, survey files open as surveys, new monitoring targets start at once, an alert's View Details opens the right device, and the sidebar is easier to read in light mode.<br>• With macOS 27 and Apple Intelligence: ask questions about your network in plain words, describe a problem to Troubleshoot, get an explanation under each tool result, type alert rules in plain English, and see short summaries on the dashboard and in alerts. Your Mac can also answer for a paired iPhone that lacks Apple Intelligence (on by default; change it in Settings). |
| description: headline | 10 professional network tools. Zero cloud. Zero ads. Zero subscriptions. Everything runs locally on your Mac. | More than 15 network tools. No accounts. No ads. No subscriptions. No tracking. Your device list and history are stored on your Mac. |
| description: intro | NetMonitor is a complete network monitoring and diagnostics toolkit built for macOS. Scan your network, discover every connected device, trace routes across the globe, and diagnose issues in seconds — all without creating an account or sending a single byte off your machine. | NetMonitor is a complete network monitoring and diagnostics toolkit built for macOS. Scan your network, discover every connected device, trace routes across the globe, and diagnose issues in seconds — all without creating an account. |
| description: device discovery | Find devices other apps miss. NetMonitor's multi-phase scanning engine uses ARP, Bonjour, TCP probes, and reverse DNS to build a complete picture of your network. See IP and MAC addresses, vendor names, open ports, running services, and connection history for every device. | Find devices other apps miss. NetMonitor's multi-phase scanning engine uses ARP, Bonjour, TCP probes, and reverse DNS to build a complete picture of your network. See IP addresses, names, open ports, running services, and connection history for every device, plus MAC addresses and vendor names where macOS shares them (macOS 27 hides MAC addresses from apps). |
| description: tools heading | 10 BUILT-IN DIAGNOSTIC TOOLS | BUILT-IN TOOLS |
| description: tools list (one line added) | (10 tool lines) | • Troubleshoot, Security Readout, SSL Monitor, Subnet Calculator, Wake on LAN, Timeline |
| description: GeoTrace section (removed) | GEOTRACE<br><br>See the physical path your traffic takes. GeoTrace plots each hop on a satellite map so you can visualize routing across cities, countries, and continents. | (removed for length; the GeoTrace tool line stays) |
| description: iPhone companion | Connect to NetMonitor on your iPhone over your local network via Bonjour. Synchronize devices, run remote diagnostics, and monitor your network from either platform. No cloud relay — communication stays on your LAN. | Pair NetMonitor on your iPhone with a QR code or typed code. The link is encrypted, only a paired iPhone can connect, and it runs over your local network via Bonjour with no cloud relay. See the devices your Mac has found on your iPhone, and run remote diagnostics from either platform. |
| description: added paragraph | (none) | With macOS 27 and Apple Intelligence, you can also ask questions about your network in plain words and get plain-language explanations of tool results. These run on your device. |
| description: closing | No data ever leaves your device. No analytics. No tracking. Just tools that work. | No account. No analytics. No ads. No tracking. Your device list and history are stored on your Mac. Some features contact online services to do their job, such as World Ping, GeoTrace, WHOIS, Speed Test, your public IP address and ISP, and maker names for devices NetMonitor can't identify on its own. |

## Evidence for each feature claim

Paths are at `5995c800`. "Core" is `Packages/NetMonitorCore/Sources/NetMonitorCore`. "OS 27" means iOS/macOS 27 with Apple Intelligence.

| Claim | Who can use it | Evidence |
|---|---|---|
| Pairing by QR or typed code, encrypted, paired iPhone only | All | Core `CompanionAuth/`; `NetMonitor-iOS/Views/Settings/MacPairingView.swift`; #605 |
| iPhone shows the Mac's devices | Paired | #624 |
| Troubleshoot: pick a problem | All, both apps | `*/Views/Tools/TroubleshootToolView.swift`; #565 |
| Describe a problem | OS 27, or iPhone with a paired Mac that has it | Core `ViewModels/TroubleshootState.swift` (`canDescribe`); Core `Insight/RoutedModelFeatures.swift`; #632 |
| Scan Label fills serial and MAC | All iPhones | Core `Insight/LabelReader.swift` (`LabelTextScanner.fields`); `NetMonitor-iOS/Views/DeviceDetail/LabelCaptureView.swift`; #560 |
| Scan Label fills maker and model | OS 27 | Core `Insight/LabelServices.swift` (`makeExtractor`) |
| Grouping a device's connections | All | #615, #619 |
| Timeline Today / 7 Days / 30 Days / All; in Tools on the Mac | All | Core `Models/TimelineRange.swift`; `NetMonitor-macOS/Views/ToolsView.swift`; #527 |
| Health score chart | All | #521 |
| Online / Offline / Not checked recently; several missed scans | All | Core `Services/PresenceFreshness.swift`; `DeviceGracePolicy`; #589, #601, #608 |
| Keeps each network's devices better separated (deliberately not "never mixes") | All; limits in #645 | #633, #645 |
| Ping TTL; device details from Map and scan results; SSL issuer | All | #748; #737, #741; #534 |
| Security Readout | Mac | `NetMonitor-macOS/Views/Tools/SecurityReadoutView.swift`; #550 |
| Closed ports disappear | All | #672 |
| Mac fixes: Close, survey files, new targets, View Details, light sidebar | Mac | #616; #678; #678; #482; #536, #678 |
| Ask, explanations, typed alert rules, summaries | OS 27 | Core `Insight/AskModel.swift`; #480, #502, #525, #562, #580, #627 |
| Summaries in reports (iOS copy only) | OS 27 | `NetMonitor-iOS/Platform/PDFReportGenerator.swift`; #495. The Mac has no report export, so its copy leaves reports out |
| Modem lights from a photo (iOS) | OS 27 | `NetMonitor-iOS/Views/Tools/ModemLightsView.swift`; #626 |
| Paired Mac helps an iPhone without the model; Mac setting on by default | OS 27 Mac | `NetMonitor-macOS/Platform/CompanionMessageHandler.swift` ("on when unset"); Core `Insight/MacInsightConsent.swift`; #623, #642 |
| "More than 15 network tools" | All | Mac `ToolsView.swift` lists 17 tools, plus Ask on OS 27 |
| "No accounts / ads / subscriptions / tracking / analytics" | All | No Sentry DSN in a store build; see `REVIEW-NOTES.md` |
| "Device list and history are stored on your Mac" | All | SwiftData store and the event file; the vendor lookup sends only the MAC prefix |
| macOS 27 hides MAC addresses | macOS 27 | Epic #376 finding; #481 |

## Why the Mac description changed

- False or misleading live claims removed: "Zero cloud", "Everything runs locally", "without ... sending a single byte off your machine", "No data ever leaves your device". The tools listed in `REVIEW-NOTES.md` contact online services.
- "10 professional network tools" undercounts the build.
- With the new text, most languages ran past 4000 characters (fr-CA 4831). So, in every locale: the new tools are one line of names; the grouping sentence stays out of Device Discovery (it's in What's New); the assistant gets one short paragraph; the GeoTrace section, which repeats the GeoTrace tool line, is removed. Longest is now 3930.
- Tool names and UI labels stay in English: the apps have no string catalogs.
- Port Forwards is not added to the description: not verified in a running Mac build.

## Pending: #718 and #719

Not in any JSON yet and not listed as known issues (lead's direction, #767). Add each bullet to What's New only if its fix ships.

- #718 (iOS): "• The Network Map and device list now refresh when you open NetMonitor or come back to it."
- #719 (iOS): "• The Network Map and Devices now show reachable Macs at their current addresses."

Check each bullet's wording against the merged fix. #736's behaviour and any #719 fix weren't reviewed for this copy.

## Translation notes

Translations are machine-written and not reviewed by native speakers. es-MX and fr-CA are close to es-ES and fr-FR; en-CA matches en-US; en-AU and en-GB differ by spelling only.
