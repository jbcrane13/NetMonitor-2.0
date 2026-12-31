import Foundation
import SwiftData
import Testing
import NetMonitorCore
@testable import NetMonitor_macOS

// MARK: - NetworkDetailView lifecycle behaviour tests

@Suite(.serialized)
@MainActor
struct NetworkDetailViewLifecycleTests {

    // MARK: - Helpers

    private func makeStore() throws -> (ModelContainer, ModelContext) {
        let schema = Schema([
            NetworkTarget.self,
            TargetMeasurement.self,
            SessionRecord.self
        ])
        let config = ModelConfiguration(UUID().uuidString, schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: [config])
        return (container, container.mainContext)
    }

    private func makeUptimeStore() throws -> (ModelContainer, ModelContext) {
        let config = ModelConfiguration(UUID().uuidString, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(for: ConnectivityRecord.self, configurations: config)
        return (container, container.mainContext)
    }

    private func makeProfile(
        id: UUID = UUID(),
        name: String = "Test Network",
        gatewayIP: String = "192.168.1.1"
    ) -> NetworkProfile {
        NetworkProfile(
            id: id,
            interfaceName: "en0",
            ipAddress: "192.168.1.10",
            network: NetworkUtilities.IPv4Network(
                networkAddress: 0xC0A80100,
                broadcastAddress: 0xC0A801FF,
                interfaceAddress: 0xC0A8010A,
                netmask: 0xFFFFFF00
            ),
            connectionType: .wifi,
            name: name,
            gatewayIP: gatewayIP,
            subnet: "192.168.1.0/24",
            isLocal: true,
            discoveryMethod: .auto
        )
    }

    // MARK: - onAppear: auto-start monitoring

    // The targets are loopback: these start the real ICMP monitor, so a check that ran before
    // stopMonitoring() must not leave the host.

    @Test("onAppear auto-start: startMonitoring() is called when session is not yet monitoring")
    func onAppearStartsMonitoringWhenNotMonitoring() throws {
        let (container, context) = try makeStore()
        _ = container

        // Insert an enabled target so startMonitoring() succeeds past the guard.
        let target = NetworkTarget(
            name: "Loopback",
            host: "127.0.0.1",
            targetProtocol: .icmp,
            isEnabled: true
        )
        context.insert(target)
        try context.save()

        let session = MonitoringSession(modelContext: context)
        #expect(session.isMonitoring == false, "Precondition: session must start not monitoring")

        // Simulate the .onAppear body:
        // if let session, !session.isMonitoring { session.startMonitoring() }
        if !session.isMonitoring {
            session.startMonitoring()
        }

        #expect(session.isMonitoring == true,
                "onAppear must call startMonitoring() when session is not yet monitoring")

        session.stopMonitoring()
    }

    @Test("onAppear auto-start: startMonitoring() is NOT called when session is already monitoring")
    func onAppearDoesNotRestartWhenAlreadyMonitoring() throws {
        let (container, context) = try makeStore()
        _ = container

        context.insert(NetworkTarget(
            name: "Loopback",
            host: "127.0.0.1",
            targetProtocol: .icmp,
            isEnabled: true
        ))
        try context.save()

        let session = MonitoringSession(modelContext: context)
        session.startMonitoring()

        let startTimeBeforeAppear = session.startTime
        #expect(session.isMonitoring == true, "Precondition: session must already be monitoring")

        // Simulate a second .onAppear (e.g. tab switch back):
        // if let session, !session.isMonitoring { session.startMonitoring() }
        if !session.isMonitoring {
            session.startMonitoring()
        }

        #expect(session.startTime == startTimeBeforeAppear,
                "onAppear must not reset startTime when session is already monitoring")

        session.stopMonitoring()
    }

    // MARK: - onAppear: UptimeViewModel initialisation and load state

    @Test("onAppear initialises UptimeViewModel and calls load() — isLoading transitions to false")
    func onAppearInitialisesUptimeViewModel() throws {
        let (uptimeContainer, uptimeContext) = try makeUptimeStore()
        // Keep the container alive for the whole test: `mainContext` does not retain it,
        // and a freed container makes the next SwiftData fetch a use-after-free trap (#309).
        defer { withExtendedLifetime(uptimeContainer) {} }

        let profileID = UUID()
        var uptimeViewModel: UptimeViewModel? = nil

        // Simulate the .onAppear body that creates UptimeViewModel and calls load():
        // let vm = UptimeViewModel(profileID: profile.id, modelContext: modelContext)
        // vm.load()
        // uptimeViewModel = vm
        if uptimeViewModel == nil {
            let vm = UptimeViewModel(profileID: profileID, modelContext: uptimeContext)
            vm.load()
            uptimeViewModel = vm
        }

        let vm = try #require(uptimeViewModel)
        #expect(vm.isLoading == false,
                "UptimeViewModel.isLoading must be false after load() is called in onAppear")
        #expect(vm.uptimePct == nil,
                "With no connectivity records, uptimePct must be nil after load()")
    }

    // MARK: - onChange: profile update propagation

    @Test("onChange profile update: first(where:) lookup returns updated profile from manager")
    func onChangeProfileUpdatePropagatesViaFirstWhere() throws {
        let suiteName = "test.networkdetailview.\(UUID())"
        let userDefaults = try #require(UserDefaults(suiteName: suiteName))
        defer { userDefaults.removeSuite(named: suiteName) }

        // Create a NetworkProfileManager with a controlled UserDefaults suite
        // and no real interface detection (empty activeProfilesProvider).
        let manager = NetworkProfileManager(
            userDefaults: userDefaults,
            activeProfilesProvider: { [] }
        )

        // Manually inject a profile into the manager.
        // addProfile() creates a new profile, so we use it to seed one.
        guard let added = manager.addProfile(
            gateway: "192.168.1.1",
            subnet: "192.168.1.0/24",
            name: "Original Name"
        ) else {
            Issue.record("addProfile returned nil — test setup failed")
            return
        }

        // Simulate the .onChange body:
        // if let updated = profileManager?.profiles.first(where: { $0.id == profile.id }) {
        //     profile = updated
        // }
        var profile = added
        if let updated = manager.profiles.first(where: { $0.id == profile.id }) {
            profile = updated
        }

        #expect(profile.id == added.id,
                "Profile ID must remain stable after onChange update")
        #expect(profile.name == "Original Name",
                "onChange lookup must return the current profile state from the manager")
    }

    @Test("onChange profile update: renamed profile is reflected via first(where:) lookup")
    func onChangeProfileUpdateReflectsRename() throws {
        let suiteName = "test.networkdetailview.rename.\(UUID())"
        let userDefaults = try #require(UserDefaults(suiteName: suiteName))
        defer { userDefaults.removeSuite(named: suiteName) }

        let manager = NetworkProfileManager(
            userDefaults: userDefaults,
            activeProfilesProvider: { [] }
        )

        guard let added = manager.addProfile(
            gateway: "10.0.0.1",
            subnet: "10.0.0.0/24",
            name: "Old Name"
        ) else {
            Issue.record("addProfile returned nil")
            return
        }

        // Simulate an in-place update (e.g. user renames the profile):
        // addProfile with the same gateway/subnet updates the existing entry.
        guard manager.addProfile(
            gateway: "10.0.0.1",
            subnet: "10.0.0.0/24",
            name: "New Name"
        ) != nil else {
            Issue.record("addProfile (rename) returned nil")
            return
        }

        // Simulate what NetworkDetailView.onChange does:
        var profile = added
        if let updated = manager.profiles.first(where: { $0.id == profile.id }) {
            profile = updated
        }

        #expect(profile.name == "New Name",
                "onChange must propagate a renamed profile's updated name via first(where:) lookup")
    }

    @Test("onChange: profile missing from manager leaves profile unchanged")
    func onChangeProfileMissingFromManagerLeavesProfileUnchanged() throws {
        let suiteName = "test.missing.\(UUID())"
        let userDefaults = try #require(UserDefaults(suiteName: suiteName))
        defer { userDefaults.removeSuite(named: suiteName) }
        let manager = NetworkProfileManager(
            userDefaults: userDefaults,
            activeProfilesProvider: { [] }
        )

        let orphanProfile = NetworkProfile(
            id: UUID(),
            interfaceName: "en0",
            ipAddress: "172.16.0.5",
            network: NetworkUtilities.IPv4Network(
                networkAddress: 0xAC100000,
                broadcastAddress: 0xAC1000FF,
                interfaceAddress: 0xAC100005,
                netmask: 0xFFFFFF00
            ),
            connectionType: .ethernet,
            name: "Orphan",
            gatewayIP: "172.16.0.1",
            subnet: "172.16.0.0/24",
            isLocal: false,
            discoveryMethod: .manual
        )

        var profile = orphanProfile

        // Simulate .onChange: profile is not in manager.profiles → no update
        if let updated = manager.profiles.first(where: { $0.id == profile.id }) {
            profile = updated
        }

        #expect(profile.id == orphanProfile.id,
                "When profile is not found in manager, the local binding must remain unchanged")
        #expect(profile.name == "Orphan",
                "Profile name must not change when first(where:) returns nil")
    }
}

// MARK: - Live diagnostics gating (#336)

// The live cards (ISP, health gauge, latency, Wi-Fi, connectivity, intel) read
// the Mac's current connection, so they may only appear under the network the
// Mac is actually on. `activeProfile` is not that signal on macOS: scanning a
// network calls switchProfile, so a manual network becomes "active" too.

@MainActor
struct NetworkDetailViewLiveDiagnosticsTests {

    private func makeManager() -> (NetworkProfileManager, NetworkProfile) {
        let suite = "NetworkDetailViewLiveDiagnosticsTests-\(UUID().uuidString)"
        // swiftlint:disable:next force_unwrapping
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let local = NetworkProfile(
            interfaceName: "en0",
            ipAddress: "192.168.1.100",
            network: NetworkUtilities.IPv4Network(
                networkAddress: 0xC0A80100,
                broadcastAddress: 0xC0A801FF,
                interfaceAddress: 0xC0A80164,
                netmask: 0xFFFFFF00
            ),
            connectionType: .wifi
        )
        let manager = NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [local] })
        return (manager, local)
    }

    @Test("The network this Mac is on shows live diagnostics")
    func localNetworkShowsLiveDiagnostics() throws {
        let (manager, local) = makeManager()
        let profile = try #require(manager.profiles.first { $0.id == local.id })
        #expect(NetworkDetailView.showsLiveDiagnostics(for: profile))
    }

    @Test("A manual network hides live diagnostics even after it becomes activeProfile")
    func manualNetworkHidesLiveDiagnosticsWhenActive() throws {
        let (manager, _) = makeManager()
        let manual = try #require(manager.addProfile(gateway: "10.20.0.1", subnet: "10.20.0.0/24", name: "Office"))
        #expect(manager.switchProfile(id: manual.id))
        #expect(manager.activeProfile?.id == manual.id)

        #expect(!NetworkDetailView.showsLiveDiagnostics(for: manual))
    }
}

// MARK: - AddNetworkSheetTests

/// Add Network must mirror `addProfile`'s rules and report what it added, so the
/// sheet never closes without a visible result (#348).
@Suite(.serialized)
@MainActor
struct AddNetworkSheetTests {

    private func makeManager() -> (NetworkProfileManager, NetworkProfile) {
        let suite = "AddNetworkSheetTests-\(UUID().uuidString)"
        // swiftlint:disable:next force_unwrapping
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let local = NetworkProfile(
            interfaceName: "en0",
            ipAddress: "192.168.1.100",
            network: NetworkUtilities.IPv4Network(
                networkAddress: 0xC0A80100,
                broadcastAddress: 0xC0A801FF,
                interfaceAddress: 0xC0A80164,
                netmask: 0xFFFFFF00
            ),
            connectionType: .wifi
        )
        let manager = NetworkProfileManager(userDefaults: defaults, activeProfilesProvider: { [local] })
        return (manager, local)
    }

    @Test("Validation accepts a gateway inside the subnet, including its edges")
    func validationAcceptsInSubnetGateway() {
        #expect(AddNetworkSheet.validate(gateway: "192.168.1.1", subnet: "192.168.1.0/24") == .valid)
        #expect(AddNetworkSheet.validate(gateway: "192.168.1.0", subnet: "192.168.1.0/24") == .valid)
        #expect(AddNetworkSheet.validate(gateway: "192.168.1.255", subnet: "192.168.1.0/24") == .valid)
        #expect(AddNetworkSheet.validate(gateway: "8.8.8.8", subnet: "0.0.0.0/0") == .valid)
        #expect(AddNetworkSheet.validate(gateway: "10.0.0.5", subnet: "10.0.0.5/32") == .valid)
    }

    @Test("Validation rejects a gateway outside the subnet")
    func validationRejectsOutOfSubnetGateway() {
        #expect(AddNetworkSheet.validate(gateway: "10.0.1.1", subnet: "10.0.0.0/24") == .gatewayOutsideSubnet)
        #expect(AddNetworkSheet.validate(gateway: "10.0.0.6", subnet: "10.0.0.5/32") == .gatewayOutsideSubnet)
    }

    @Test("Validation rejects malformed gateways and subnets")
    func validationRejectsBadFormats() {
        #expect(AddNetworkSheet.validate(gateway: "", subnet: "10.0.0.0/24") == .invalidGateway)
        #expect(AddNetworkSheet.validate(gateway: "10.0.0", subnet: "10.0.0.0/24") == .invalidGateway)
        #expect(AddNetworkSheet.validate(gateway: "10.0.0.1", subnet: "10.0.0.0") == .invalidSubnet)
        #expect(AddNetworkSheet.validate(gateway: "10.0.0.1", subnet: "10.0.0.0/33") == .invalidSubnet)
        #expect(AddNetworkSheet.validate(gateway: "10.0.0.1", subnet: "10.0.0/24") == .invalidSubnet)
    }

    @Test("Gateway tick is red for a gateway outside the subnet (#354)")
    func gatewayIndicatorRejectsOutOfSubnetGateway() {
        #expect(!AddNetworkSheet.gatewayIndicatorIsValid(gateway: "10.0.1.1", subnet: "10.0.0.0/24"))
        #expect(!AddNetworkSheet.gatewayIndicatorIsValid(gateway: "192.168.2.1", subnet: "192.168.1.0/24"))
    }

    @Test("Gateway tick is green inside the subnet, and judges format alone when the subnet is invalid")
    func gatewayIndicatorAcceptsInSubnetOrUnjudgeableGateway() {
        #expect(AddNetworkSheet.gatewayIndicatorIsValid(gateway: "10.0.0.1", subnet: "10.0.0.0/24"))
        // The subnet field shows its own error; the gateway can't be judged against it yet.
        #expect(AddNetworkSheet.gatewayIndicatorIsValid(gateway: "10.0.0.1", subnet: ""))
        #expect(AddNetworkSheet.gatewayIndicatorIsValid(gateway: "10.0.0.1", subnet: "10.0.0.0/99"))
        #expect(!AddNetworkSheet.gatewayIndicatorIsValid(gateway: "10.0.0", subnet: "10.0.0.0/24"))
        #expect(!AddNetworkSheet.gatewayIndicatorIsValid(gateway: "", subnet: "10.0.0.0/24"))
    }

    @Test("Validation passes exactly when addProfile accepts the input")
    func validationMatchesAddProfile() {
        let inputs: [(String, String)] = [
            ("10.0.0.1", "10.0.0.0/24"),
            ("10.0.1.1", "10.0.0.0/24"),
            ("10.0.0.255", "10.0.0.0/24"),
            ("172.16.5.1", "172.16.0.0/16"),
            ("172.17.0.1", "172.16.0.0/16"),
            ("10.0.0.1", "10.0.0.0/33"),
            ("bogus", "10.0.0.0/24")
        ]
        for (gateway, subnet) in inputs {
            let (manager, _) = makeManager()
            let accepted = manager.addProfile(gateway: gateway, subnet: subnet, name: "") != nil
            #expect(
                (AddNetworkSheet.validate(gateway: gateway, subnet: subnet) == .valid) == accepted,
                "\(gateway) in \(subnet)"
            )
        }
    }

    @Test("Adding the current network reports the local profile so it gets selected")
    func addingCurrentNetworkReportsLocalProfile() throws {
        let (manager, local) = makeManager()
        let current = try #require(manager.profiles.first { $0.id == local.id })
        var reported: NetworkProfile?

        let dismisses = AddNetworkSheet.add(
            gateway: current.gatewayIP,
            subnet: current.subnet,
            name: "",
            to: manager,
            onAdded: { reported = $0 }
        )

        #expect(dismisses)
        #expect(reported?.id == local.id)
        #expect(reported?.isLocal == true)
    }

    @Test("Re-adding a manual network reports the same, renamed profile")
    func readdingManualNetworkReportsSameProfile() throws {
        let (manager, _) = makeManager()
        let first = try #require(manager.addProfile(gateway: "10.20.0.1", subnet: "10.20.0.0/24", name: "Office"))
        var reported: NetworkProfile?

        let dismisses = AddNetworkSheet.add(
            gateway: "10.20.0.1",
            subnet: "10.20.0.0/24",
            name: "HQ",
            to: manager,
            onAdded: { reported = $0 }
        )

        #expect(dismisses)
        #expect(reported?.id == first.id)
        #expect(reported?.name == "HQ")
    }

    @Test("A rejected add keeps the sheet open and selects nothing")
    func rejectedAddKeepsSheetOpen() {
        let (manager, _) = makeManager()
        let countBefore = manager.profiles.count
        var reported: NetworkProfile?

        let dismisses = AddNetworkSheet.add(
            gateway: "10.0.1.1",
            subnet: "10.0.0.0/24",
            name: "",
            to: manager,
            onAdded: { reported = $0 }
        )

        #expect(!dismisses)
        #expect(reported == nil)
        #expect(manager.profiles.count == countBefore)
    }
}
