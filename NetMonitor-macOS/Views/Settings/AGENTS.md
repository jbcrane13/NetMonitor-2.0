<!-- Parent: ../AGENTS.md -->
<!-- Generated: 2026-02-18 -->

# NetMonitor-macOS/Views/Settings

## Purpose
Seven settings panels presented in the macOS Settings window (`Settings` scene). Each panel covers a distinct configuration area.

## Key Files

| File | Description |
|------|-------------|
| `GeneralSettingsView.swift` | Launch at login, startup behavior, general preferences |
| `MonitoringSettingsView.swift` | Check intervals, failure thresholds, retry counts |
| `NetworkSettingsView.swift` | DNS server override, scan timeout, TCP probe ports |
| `NotificationSettingsView.swift` | Alert rules for target down, high latency, new devices |
| `AppearanceSettingsView.swift` | Theme (system/light/dark), accent color |
| `CompanionSettingsView.swift` | iOS companion service toggle, port config, "Answer model requests from iPhone" (`settings_toggle_answersInsight`, on by default: explanations and summaries #457, typed rules and symptoms #586), paired iPhones with Remove… (#590) |
| `CompanionPairingSheet.swift` | Pair iPhone… (#590): one-time QR and typed code, then the comparison code to confirm |
| `DataSettingsView.swift` | Retention period, CSV export, clear all data |
| `DataExporter.swift` | Writes devices, targets and measurements to one CSV file; `DataExportStatus` outlives the page |
| `AcknowledgementsSheet.swift` | Licence notices of the shipped packages (#716), opened from General → About; the list is `ThirdPartyNotice` in NetMonitorCore |

## For AI Agents

### macOS Settings Pattern
- Use `Form` + `Section` (not `List`) for macOS settings layout
- Use `LabeledContent` for key-value rows
- Persist settings via `UserDefaults` or `AppSettings` observable — not SwiftData
- Each view is a standalone `View` struct with `@AppStorage` or injected settings

### Dependencies
- `../Platform/CompanionService.swift` — companion toggle
- `NetMonitorCore` — shared model types

<!-- MANUAL: -->
