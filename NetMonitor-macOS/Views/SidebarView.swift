import AppKit
import SwiftUI
import NetMonitorCore
import SwiftData

enum SidebarSelection: Hashable {
    case network(UUID)
    case section(NavigationSection)
    case tool(NetworkTool)
}

struct SidebarView: View {
    @Binding var selection: SidebarSelection?
    var onAddNetwork: () -> Void = {}

    @Environment(NetworkProfileManager.self) private var profileManager
    // periphery:ignore
    @Environment(MonitoringSession.self) private var monitoringSession: MonitoringSession?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.modelContext) private var modelContext
    @Query(LocalDeviceQueries.recents()) private var devices: [LocalDevice]

    /// How many devices each network has (a group lives on one network).
    static func deviceCounts(_ devices: [DeviceProjection]) -> [UUID: Int] {
        devices.reduce(into: [:]) { counts, device in
            if let network = device.primary.networkProfileID {
                counts[network, default: 0] += 1
            }
        }
    }

    private var headerText: Color {
        colorScheme == .dark ? .white : Color(red: 51/255, green: 65/255, blue: 85/255)
    }

    var body: some View {
        // Devices, not rows (#594): a device of several interfaces counts once.
        // `devices` (the query) only triggers the recount.
        let deviceCounts = devices.isEmpty ? [:] : Self.deviceCounts(LocalDeviceQueries.recentDevices(in: .allNetworks, in: modelContext))
        List(selection: $selection) {
                Section {
                    ForEach(profileManager.profiles) { profile in
                        let isActive = profileManager.activeProfile?.id == profile.id
                        let deviceCount = deviceCounts[profile.id] ?? 0
                        SidebarRow(
                            title: profile.displayName,
                            icon: profile.connectionType.iconName,
                            isSelected: selection == .network(profile.id),
                            badge: isActive ? "ACTIVE" : nil,
                            badgeColor: MacTheme.Colors.success,
                            deviceCount: deviceCount > 0 ? deviceCount : nil
                        )
                        .tag(SidebarSelection.network(profile.id))
                        .accessibilityIdentifier("sidebar_row_network\(profile.id)")
                    }
                } header: {
                    HStack {
                        Text("NETWORKS")
                            .font(.system(size: 10, weight: .black))
                            .foregroundColor(headerText)
                            .tracking(1.5)
                        Spacer()
                        Button(action: onAddNetwork) {
                            Image(systemName: "plus.square.fill")
                                .font(.system(size: 14))
                                .foregroundColor(headerText)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("sidebar_button_addNetwork")
                    }
                    .padding(.vertical, 4)
                    .accessibilityElement(children: .contain)
                }

                Section {
                    ForEach(NavigationSection.allCases) { section in
                        SidebarRow(
                            title: section.rawValue.uppercased(),
                            icon: section.iconName,
                            isSelected: selection == .section(section),
                            badge: badgeText(for: section),
                            badgeColor: badgeColor(for: section)
                        )
                        .tag(SidebarSelection.section(section))
                        .accessibilityIdentifier("sidebar_nav_\(section.rawValue.lowercased())")
                    }
                } header: {
                    Text("COMMAND")
                        .font(.system(size: 10, weight: .black))
                        .foregroundColor(headerText)
                        .tracking(1.5)
                        .padding(.top, 12)
                }
        }
        .scrollContentBackground(.hidden)
        // Light mode draws the selected row's fill itself (SidebarRow), so the system's selection
        // highlight must not show under the marker (#540). The selection stays real: keys, ⌘ shortcuts
        // and VoiceOver work as in dark mode.
        .background(NativeSelectionHighlight(isHidden: colorScheme == .light))
        .background(
            ZStack {
                MacTheme.Colors.backgroundGradientStart
                    .ignoresSafeArea()

                // Subtle blue shimmer at top of sidebar
                RadialGradient(
                    colors: [MacTheme.Colors.shimmerBlue.opacity(0.15), .clear],
                    center: UnitPoint(x: 0.5, y: -0.15),
                    startRadius: 0,
                    endRadius: 250
                )
                .ignoresSafeArea()
            }
        )
        .navigationTitle("NetMonitor")
        .frame(minWidth: 240)
    }
}

// periphery:ignore
struct ProfilePill: View {
    let profile: NetworkProfile
    let isActive: Bool
    let isSelected: Bool

    @Environment(\.appAccentColor) private var accentColor

    var body: some View {
        VStack(spacing: 4) {
            ZStack {
                RoundedRectangle(cornerRadius: 10)
                    .fill(isSelected ? MacTheme.Colors.sidebarActive : MacTheme.Colors.subtleBackground)
                    .frame(width: 44, height: 44)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(isSelected ? accentColor : MacTheme.Colors.crystalBorder, lineWidth: 1)
                    )

                Image(systemName: profile.connectionType.iconName)
                    .font(.system(size: 18))
                    .foregroundStyle(isSelected ? MacTheme.Colors.sidebarTextPrimary : MacTheme.Colors.sidebarTextSecondary)

                if isActive {
                    Circle()
                        .fill(MacTheme.Colors.success)
                        .frame(width: 8, height: 8)
                        .overlay(Circle().stroke(MacTheme.Colors.crystalBorder, lineWidth: 1.5))
                        .offset(x: 18, y: -18)
                }
            }

            Text(profile.displayName)
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(isSelected ? MacTheme.Colors.sidebarTextPrimary : MacTheme.Colors.sidebarTextSecondary)
                .lineLimit(1)
                .frame(width: 50)
        }
    }
}

struct SidebarRow: View {
    let title: String
    let icon: String
    let isSelected: Bool
    let badge: String?
    let badgeColor: Color
    var deviceCount: Int? = nil

    @Environment(\.appAccentColor) private var accentColor
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    /// `--uitest-increase-contrast` under `--uitesting` stands in for the system-wide Increase Contrast
    /// setting, so the outline can be measured without changing the Mac's settings.
    private static let forcesIncreasedContrast = ProcessInfo.processInfo.arguments.contains("--uitesting")
        && ProcessInfo.processInfo.arguments.contains("--uitest-increase-contrast")

    // Picked in SwiftUI space so we bypass NSAppearance vibrancy and List's
    // sidebar-row foreground override — both of which were dimming the text.
    private var primaryText: Color {
        colorScheme == .dark ? .white : Color(red: 15/255, green: 23/255, blue: 42/255)
    }

    private var secondaryText: Color {
        colorScheme == .dark ? .white : Color(red: 51/255, green: 65/255, blue: 85/255)
    }

    /// The user's accent, darkened in light mode to meet 3:1 on the sidebar (#540).
    private var markerColor: Color {
        MacTheme.Colors.sidebarAccent(accentColor, isDark: colorScheme == .dark)
    }

    var body: some View {
        HStack(spacing: 10) {
            // Active Indicator
            if isSelected {
                RoundedRectangle(cornerRadius: 2)
                    .fill(markerColor)
                    .frame(width: 3, height: 16)
                    .shadow(color: markerColor.opacity(0.5), radius: 4)
            } else {
                Spacer().frame(width: 3)
            }

            Image(systemName: icon)
                .font(.system(size: 14, weight: isSelected ? .bold : .medium))
                .foregroundColor(isSelected ? markerColor : secondaryText)
                .frame(width: 20)

            Text(title)
                .font(.system(size: 13, weight: isSelected ? .bold : .semibold))
                .foregroundColor(isSelected ? primaryText : secondaryText)

            Spacer()

            // Device count badge (subtle, for network rows)
            if let count = deviceCount {
                Text("\(count)")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundColor(secondaryText)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(MacTheme.Colors.subtleBackground, in: RoundedRectangle(cornerRadius: 4))
            }

            // Main badge (ACTIVE, status counts, etc.)
            if let badge = badge {
                Text(badge)
                    .font(.system(size: 9, weight: .black, design: .monospaced))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(badgeColor.opacity(isSelected ? 0.9 : 0.7), in: RoundedRectangle(cornerRadius: 4))
                    .overlay(
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(badgeColor.opacity(0.6), lineWidth: 1)
                    )
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 8)
        .background(
            isSelected && colorScheme == .dark ? MacTheme.Colors.sidebarActive.opacity(0.5) : Color.clear,
            in: RoundedRectangle(cornerRadius: 6)
        )
        .contentShape(Rectangle())
        // Light mode draws the selected row's fill itself, so the marker's contrast is measured on
        // the fill that shows, not on the system's selection blue (#540). The fill is barely darker
        // than the sidebar (1.09:1), so with Increase Contrast the row also gets an outline in the
        // secondary text colour, over 3:1 against both the fill and the sidebar.
        .listRowBackground(
            isSelected && colorScheme == .light
                ? MacTheme.Colors.sidebarActive.overlay {
                    if colorSchemeContrast == .increased || Self.forcesIncreasedContrast {
                        Rectangle().strokeBorder(secondaryText, lineWidth: 2)
                    }
                }
                : nil
        )
    }
}

extension SidebarView {
    private func badgeText(for _: NavigationSection) -> String? {
        return nil
    }

    private func badgeColor(for _: NavigationSection) -> Color {
        return MacTheme.Colors.info
    }
}

#Preview {
    @Previewable @State var selection: SidebarSelection? = .section(.tools)

    SidebarView(selection: $selection)
        .environment(NetworkProfileManager())
}

/// Hides the sidebar table's native selection highlight (selection itself is untouched). The table
/// may reset its style when rows reload, resize or the selection changes, so it is applied again on
/// each. Only the sidebar's own table is touched: the search never leaves the sidebar's split-view
/// pane, so a detail pane's table (Targets, Port Forwards) keeps its highlight.
private struct NativeSelectionHighlight: NSViewRepresentable {
    let isHidden: Bool

    @MainActor
    final class Coordinator {
        /// The style the table had before light mode hid its highlight.
        var original: NSTableView.SelectionHighlightStyle?
        weak var table: NSTableView?
        var observers: [any NSObjectProtocol] = []
        var styleObservation: NSKeyValueObservation?
        var hidden = false

        func observe(_ table: NSTableView) {
            let center = NotificationCenter.default
            // Selection, focus and size changes (a reload of rows resizes the table) redraw the selection.
            let sources: [(Notification.Name, AnyObject?)] = [
                (NSTableView.selectionDidChangeNotification, table),
                (NSView.frameDidChangeNotification, table),
                (NSWindow.didBecomeKeyNotification, table.window),
                (NSWindow.didResignKeyNotification, table.window)
            ]
            observers = sources.map { name, object in
                center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.apply() }
                }
            }
            // And whenever the table's own style is set back.
            styleObservation = table.observe(\.selectionHighlightStyle) { [weak self] _, _ in
                Task { @MainActor in self?.apply() }
            }
        }

        func apply() {
            guard let table else { return }
            if hidden {
                if table.selectionHighlightStyle != .none {
                    original = table.selectionHighlightStyle
                    table.selectionHighlightStyle = .none
                }
            } else if let original, table.selectionHighlightStyle != original {
                table.selectionHighlightStyle = original
            }
        }

        /// Stops watching and gives the table its own style back.
        func detach() {
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            styleObservation = nil
            hidden = false
            apply()
            table = nil
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        context.coordinator.hidden = isHidden
        Self.attach(view, context.coordinator, attemptsLeft: 20)
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.detach()
    }

    /// Finds the sidebar's table, the nearest one above this view's background, without climbing past
    /// the sidebar's split-view pane, and watches it. The table may not be in the hierarchy yet, so it
    /// retries; if none is found, nothing is touched.
    private static func attach(_ view: NSView, _ coordinator: Coordinator, attemptsLeft: Int) {
        DispatchQueue.main.async {
            if coordinator.table == nil {
                var ancestor = view.superview
                while let current = ancestor, tables(in: current).isEmpty, !(current.superview is NSSplitView) {
                    ancestor = current.superview
                }
                coordinator.table = ancestor.flatMap { tables(in: $0).first }
                if let table = coordinator.table {
                    coordinator.observe(table)
                } else if attemptsLeft > 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                        attach(view, coordinator, attemptsLeft: attemptsLeft - 1)
                    }
                }
            }
            coordinator.apply()
        }
    }

    private static func tables(in view: NSView) -> [NSTableView] {
        (view as? NSTableView).map { [$0] } ?? view.subviews.flatMap(tables(in:))
    }
}
