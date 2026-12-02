import NetMonitorCore
import SwiftUI

/// "Which network is this?" (#628 PR B): asked when the Mac's router differs from the one a
/// same-subnet network was identified by. Until it is answered, that network's saved devices read
/// "Not checked: which network is this?" and scans save nothing to them.
struct NetworkIdentityCard: View {
    let identity: NetworkIdentityController

    var body: some View {
        if identity.needsNewerBuild {
            card(
                title: "Network recognition needs a newer NetMonitor",
                detail: "Its saved file is from a newer version, so devices aren't saved here. Update NetMonitor to use it."
            ) {
                EmptyView()
            }
        } else if identity.isDamaged {
            card(title: "Network recognition is paused", detail: Self.pausedDetail(startOverUnreadable: identity.startOverUnreadable)) {
                Button("Start over") { identity.startOver() }
                    .accessibilityIdentifier("devices_identity_startOver")
            }
        } else {
            if identity.rebuiltAfterSettingAside {
                card(title: "Network recognition was rebuilt", detail: Self.rebuiltDetail) {
                    Button("OK") { identity.acknowledgeRebuild() }
                        .accessibilityIdentifier("devices_identity_rebuiltOK")
                }
            }
            if identity.saveFailed {
                card(
                    title: "Couldn't save which network this is",
                    detail: "Nothing was lost. Until it's saved, this network's devices are shown as history."
                ) {
                    Button("Try again") { identity.retrySave() }
                        .accessibilityIdentifier("devices_identity_retry")
                }
            }
            if identity.canReidentify, identity.question == nil {
                // Recognized with no IPv6 router, by an earlier answer: a wrong one can be corrected.
                HStack(spacing: 6) {
                    Text("Recognized by your earlier answer (no IPv6 router).")
                        .font(.caption)
                        .foregroundStyle(MacTheme.Colors.labelSecondary)
                        .accessibilityIdentifier("devices_identity_reidentify_text")
                    Button("Not this network?") { identity.reidentifyWithoutHint() }
                        .controlSize(.small)
                        .accessibilityIdentifier("devices_identity_button_reidentify")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("devices_identity_reidentify")
            }
            if let question = identity.question {
                questionCard(question)
                if identity.isCheckingNetwork {
                    Text("Checking the network… Answer again in a moment.")
                        .font(.caption)
                        .foregroundStyle(MacTheme.Colors.labelSecondary)
                        .padding(.horizontal, 24)
                        .accessibilityIdentifier("devices_identity_checking")
                }
            }
        }
    }

    @ViewBuilder
    private func questionCard(_ question: IdentityQuestion) -> some View {
        switch question {
        case .whichNetwork(_, _, let options):
            card(
                title: "Which network is this?",
                detail: "This Mac's router changed. Until you choose, saved devices are shown as history and scans don't save to them."
            ) {
                ForEach(options, id: \.self) { option in
                    Button("Same as \(label(option))") { identity.answer(.same(option), to: question) }
                        .accessibilityIdentifier("devices_identity_same_\(option.uuidString)")
                }
                Button("New network") { identity.answer(.newNetwork, to: question) }
                    .accessibilityIdentifier("devices_identity_new")
            }
        case .isLegacy(_, _, let record):
            card(
                title: "Is this \(summary(record).name ?? "the network you used before")?",
                detail: "\(Self.describe(summary(record), now: .now)). Until you choose, its devices are shown as history."
            ) {
                Button("Yes") { identity.answer(.same(record), to: question) }
                    .accessibilityIdentifier("devices_identity_same_\(record.uuidString)")
                Button("New network") { identity.answer(.newNetwork, to: question) }
                    .accessibilityIdentifier("devices_identity_new")
            }
        case .forgottenThisConnection(_, let options):
            card(
                title: "Which network is this?",
                detail: "This network has no IPv6 router to recognize it by. Your answer is remembered for this network without one."
            ) {
                ForEach(options, id: \.self) { option in
                    Button(label(option)) { identity.answer(.thisConnection(option), to: question) }
                        .accessibilityIdentifier("devices_identity_same_\(option.uuidString)")
                }
                Button("New network") { identity.answer(.newNetwork, to: question) }
                    .accessibilityIdentifier("devices_identity_new")
            }
        }
    }

    private func summary(_ id: UUID) -> IdentityOptionSummary {
        identity.optionSummaries[id] ?? IdentityOptionSummary()
    }

    private func label(_ id: UUID) -> String {
        Self.describe(summary(id), now: .now)
    }

    /// The paused card's detail. After a Start over refused because the file exists but can't be read
    /// right now (#648), nothing was changed and the user tries again.
    static func pausedDetail(startOverUnreadable: Bool) -> String {
        startOverUnreadable
            ? "Its saved file can't be read right now, so nothing was changed. Try again in a moment: "
            + "if it still can't be read then, it's kept aside and network recognition is rebuilt from the networks it knew."
            : "Its saved file couldn't be read, so devices aren't saved. "
            + "Starting over keeps your devices and asks again which network this is."
    }

    /// After a Start over set an unreadable file aside (#648 round 2).
    static let rebuiltDetail = "Its saved file still couldn't be read, so the old file was kept aside and network recognition "
        + "was rebuilt from the networks it knew. Your devices are kept; it may ask again which network this is."

    /// "Home office · 12 saved devices · last scanned 3 days ago" (#645): what tells two sites on one
    /// subnet apart. The name only when the user gave one.
    static func describe(_ summary: IdentityOptionSummary, now: Date) -> String {
        let devices = summary.savedDevices == 1 ? "1 saved device" : "\(summary.savedDevices) saved devices"
        let scanned = summary.lastScanned.map { "last scanned \(PresenceFreshness.relativeText(since: $0, now: now))" } ?? "never scanned"
        return ([summary.name, devices, scanned] as [String?]).compactMap { $0 }.joined(separator: " · ")
    }

    private func card(title: String, detail: String, @ViewBuilder actions: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: "questionmark.circle")
                .font(.headline)
                .accessibilityIdentifier("devices_identity_title")
            Text(detail)
                .font(.callout)
                .foregroundStyle(MacTheme.Colors.labelSecondary)
                .accessibilityIdentifier("devices_identity_detail")
            HStack(spacing: 8) {
                actions()
            }
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(MacTheme.Colors.chartSurfaceShallow, in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        // Its own container keeps the title's and buttons' identifiers from the screen's.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("devices_identity_card")
        // What each option holds, as of now rather than when it was asked.
        .onAppear { identity.refreshOptionSummaries() }
    }
}

/// A one-line pointer to the card (#645), wherever a held network's rows read as history: the
/// dashboard's device panel for that network and the menu bar popover.
struct NetworkIdentityBanner: View {
    let identity: NetworkIdentityController
    /// The screen it's on, for its accessibility IDs: "dashboard" or "menubar".
    let screen: String
    /// The panel's network; nil (the menu bar) for whichever network is held.
    var networkID: UUID?
    /// The menu bar popover draws on a system background: system colors there (project theme note).
    var usesSystemColors = false
    let open: () -> Void

    private var textColor: Color {
        usesSystemColors ? .secondary : MacTheme.Colors.labelSecondary
    }

    private var applies: Bool {
        if identity.needsNewerBuild {
            return networkID == nil
        }
        if identity.isDamaged || identity.saveFailed {
            return networkID == nil || identity.heldNetworkIDs.contains(networkID ?? UUID())
        }
        return networkID.map(identity.heldNetworkIDs.contains) ?? !identity.heldNetworkIDs.isEmpty
    }

    private var text: String {
        if identity.needsNewerBuild {
            return "Network recognition needs a newer NetMonitor"
        }
        if identity.isDamaged {
            return "Network recognition is paused"
        }
        if identity.saveFailed {
            return "Couldn't save which network this is"
        }
        return identity.question == nil ? "Identifying which network this is…" : "Which network is this?"
    }

    var body: some View {
        if applies {
            HStack(spacing: 6) {
                Image(systemName: "questionmark.circle")
                    .foregroundStyle(textColor)
                    .accessibilityHidden(true)
                Text(text)
                    .font(.caption)
                    .foregroundStyle(textColor)
                    .accessibilityIdentifier("\(screen)_identity_text")
                if identity.question != nil || identity.saveFailed || identity.isDamaged {
                    Button("Answer", action: open)
                        .controlSize(.small)
                        .accessibilityIdentifier("\(screen)_identity_button_answer")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("\(screen)_identity_banner")
        }
    }
}
