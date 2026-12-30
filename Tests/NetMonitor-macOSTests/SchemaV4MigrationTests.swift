import Foundation
import NetMonitorCore
import NetworkScanKit
import SwiftData
import Testing
@testable import NetMonitor_macOS

/// #561, #594 (design v3.1): SchemaV3 (frozen, 2.3) → SchemaV4 adds optional serial and
/// device-group fields, a lightweight migration. Fixtures opened through the current plan
/// still preserve these fields and every value outside the vendor rebuild.
@Suite("Schema migration V3 → V4", .serialized)
@MainActor
struct SchemaV4MigrationTests {

    private func copyFixture(_ name: String) throws -> (directory: URL, store: URL) {
        let fixture = try #require(
            Bundle(for: V4FixtureToken.self).url(forResource: name, withExtension: "store"), "fixture \(name) missing from the test bundle"
        )
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "netmonitor-v4-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = directory.appending(path: "default.store")
        try FileManager.default.copyItem(at: fixture, to: store)
        return (directory, store)
    }

    @Test("The frozen SchemaV3 is exactly what 2.3 wrote: the fixture opens as V3 with no migration")
    func frozenV3MatchesShippedStore() throws {
        let (directory, url) = try copyFixture("v2.3-default")
        defer { try? FileManager.default.removeItem(at: directory) }
        let schema = Schema(versionedSchema: SchemaV3.self)
        let container = try ModelContainer(
            for: schema, migrationPlan: OnlyV3Plan.self,
            configurations: [ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none)]
        )
        #expect(try container.mainContext.fetchCount(FetchDescriptor<SchemaV3.LocalDevice>()) == 3)
    }

    @Test("A 2.3 store migrates through the bootstrap with every stored value unchanged")
    func v23StoreKeepsEveryValue() throws {
        let (directory, url) = try copyFixture("v2.3-default")
        defer { try? FileManager.default.removeItem(at: directory) }
        let before = try StoreDump(url)
        #expect(before.rowCount == 7)

        let outcome = try MacPersistence.makeOutcome(storeURL: url, inMemory: false)
        #expect(!outcome.isDegraded, "fell back: \(outcome.recovery?.diagnosticText ?? "")")
        let rows = try outcome.store.mainContext.fetch(FetchDescriptor<LocalDevice>())
        #expect(rows.count == 3)
        for row in rows {
            #expect(row.serialNumber == nil && row.serialSource == nil)
            #expect(row.deviceGroupID == nil && row.groupPrimaryID == nil && row.groupSource == nil)
            #expect(row.notSameAsIDs == nil && row.bonjourHost == nil && row.bonjourHostSeenAt == nil)
        }
        let studio = try #require(rows.first { $0.ipAddress == "192.168.1.20" })
        #expect(studio.identity.model == IdentityValue("Mac16,10", source: .bonjour))
        #expect(studio.identity.maker == IdentityValue("Apple", source: .userConfirmed))
        #expect(studio.identity.friendlyName == IdentityValue("Studio Display Mac", source: .upnp))
        #expect(studio.notes == "Desk machine\nSerial: C02XYZ123\nSerial: C02XYZ123")
        withExtendedLifetime(outcome.store) {}

        let after = try StoreDump(url, onlyColumns: before.columns)
        #expect(after == before)
    }

    @Test("Every shipped fixture takes the device-group fields", arguments: ["v2.2-default", "v2.2.3-default", "v2.3-default"])
    func shippedFixturesTakeTheGroupFields(name: String) throws {
        let (directory, url) = try copyFixture(name)
        defer { try? FileManager.default.removeItem(at: directory) }
        let outcome = try MacPersistence.makeOutcome(storeURL: url, inMemory: false)
        #expect(!outcome.isDegraded, "fell back: \(outcome.recovery?.diagnosticText ?? "")")
        let context = outcome.store.mainContext
        let row = try #require(try context.fetch(FetchDescriptor<LocalDevice>()).first)
        let group = UUID()
        row.identity = row.identity.merging(DeviceIdentity(serial: IdentityValue("S1", source: .userConfirmed)))
        row.deviceGroupID = group
        row.groupPrimaryID = row.id
        row.notSameAsIDs = [UUID()]
        row.bonjourHost = "studio.local"
        try context.save()
        let reread = try #require(try ModelContext(outcome.store).fetch(FetchDescriptor<LocalDevice>()).first { $0.id == row.id })
        #expect(reread.serialNumber == "S1")
        #expect(reread.deviceGroupID == group)
        #expect(reread.notSameAsIDs?.count == 1)
        #expect(reread.bonjourHost == "studio.local")
    }

    /// V2 → V3 rebuilds `vendor` from the MAC prefix and may move the old vendor into
    /// `manufacturer` (#462); every other stored value must survive the whole chain.
    ///
    /// `openPorts` and `discoveredServices` are compared by value, as the old and the new models read them, not by bytes:
    /// macOS 15 stores the same list in another format when it saves the row (#953). Order counts, and a missing list
    /// isn't an empty one. Every other column is compared byte for byte.
    @Test("2.2 and 2.2.3 stores keep every stored value except the vendor rebuild", arguments: ["v2.2-default", "v2.2.3-default"])
    func olderStoresKeepEveryValue(name: String) throws {
        let (directory, url) = try copyFixture(name)
        defer { try? FileManager.default.removeItem(at: directory) }
        var compared = try StoreDump(url).columns
        let leftOut = ["ZVENDOR", "ZMANUFACTURER"]
        let byValue = ["ZOPENPORTS", "ZDISCOVEREDSERVICES"]
        compared["ZLOCALDEVICE"] = compared["ZLOCALDEVICE"]?.filter { !leftOut.contains($0) && !byValue.contains($0) }
        let before = try StoreDump(url, onlyColumns: compared)
        #expect(before.rowCount > 0)
        let listsBefore = try shippedLists(name)
        let outcome = try MacPersistence.makeOutcome(storeURL: url, inMemory: false)
        #expect(!outcome.isDegraded, "fell back: \(outcome.recovery?.diagnosticText ?? "")")
        withExtendedLifetime(outcome.store) {}
        #expect(try StoreDump(url, onlyColumns: compared) == before)
        let rows = try ModelContext(outcome.store).fetch(FetchDescriptor<LocalDevice>())
        let listsAfter = rows.map { SavedLists(id: $0.id, ports: $0.openPorts, services: $0.discoveredServices) }
        #expect(Set(listsAfter) == listsBefore)
    }

    @Test("V2 migration preserves each device's port and service lists in order")
    func generatedV2StoreKeepsDeviceLists() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "netmonitor-v2-lists-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "default.store")

        let samples: [(ports: [Int]?, services: [String]?)] = [
            ([443, 22, 80], ["_smb._tcp", "_http._tcp", "_ssh._tcp"]),
            ([631, 53, 139], ["_ipp._tcp", "_airplay._tcp", "_raop._tcp"]),
            ([], []),
            (nil, nil)
        ]
        let expectedLists = try samples.enumerated().map { index, sample in
            let id = try #require(UUID(uuidString: "00000000-0000-4000-8000-00000000010\(index)"))
            return SavedLists(id: id, ports: sample.ports, services: sample.services)
        }
        do {
            let schema = Schema(versionedSchema: SchemaV2.self)
            let container = try ModelContainer(
                for: schema, migrationPlan: OnlyV2Plan.self,
                configurations: [ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none)]
            )
            let context = ModelContext(container)
            context.autosaveEnabled = false
            for (index, expected) in expectedLists.enumerated() {
                let mac = String(format: "02:00:00:00:00:%02X", index)
                let device = SchemaV2.LocalDevice(id: expected.id, ipAddress: "192.0.2.\(10 + index)", macAddress: mac)
                device.openPorts = expected.ports
                device.discoveredServices = expected.services
                context.insert(device)
            }
            try context.save()
        }

        do {
            let outcome = try MacPersistence.makeOutcome(storeURL: url, inMemory: false)
            try #require(!outcome.isDegraded, "V2 migration fell back: \(outcome.recovery?.diagnosticText ?? "")")
            let rows = try ModelContext(outcome.store).fetch(FetchDescriptor<LocalDevice>())
            #expect(rows.count == expectedLists.count)
            for expected in expectedLists {
                let device = try #require(rows.first { $0.id == expected.id }, "Missing migrated device \(expected.id)")
                #expect(device.openPorts == expected.ports, "Port list for device \(expected.id)")
                #expect(device.discoveredServices == expected.services, "Service list for device \(expected.id)")
            }
        }
    }

    /// Every device's saved lists in a fixture, read on a separate copy by the models that wrote it.
    private func shippedLists(_ name: String) throws -> Set<SavedLists> {
        let (directory, url) = try copyFixture(name)
        defer { try? FileManager.default.removeItem(at: directory) }
        guard name == "v2.2-default" else {
            let context = try ModelContext(openAsWritten(SchemaV2.self, url))
            let rows = try context.fetch(FetchDescriptor<SchemaV2.LocalDevice>())
            return Set(rows.map { SavedLists(id: $0.id, ports: $0.openPorts, services: $0.discoveredServices) })
        }
        let context = try ModelContext(openAsWritten(SchemaV1.self, url))
        let rows = try context.fetch(FetchDescriptor<SchemaV1.LocalDevice>())
        let device = try #require(rows.first)
        #expect(device.openPorts == [22, 445], "the fixture must have a list to lose")
        #expect(device.discoveredServices == ["_ssh._tcp"], "the fixture must have a list to lose")
        return Set(rows.map { SavedLists(id: $0.id, ports: $0.openPorts, services: $0.discoveredServices) })
    }

    private func openAsWritten(_ version: any VersionedSchema.Type, _ url: URL) throws -> ModelContainer {
        let schema = Schema(versionedSchema: version)
        return try ModelContainer(for: schema, configurations: [ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none)])
    }

    @Test("A 5,000-device V2 store migrates with every device kept")
    func largeV2StoreMigrates() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "netmonitor-v4-large-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "default.store")
        do {
            let schema = Schema(versionedSchema: SchemaV2.self)
            let container = try ModelContainer(
                for: schema, migrationPlan: OnlyV2Plan.self,
                configurations: [ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none)]
            )
            let context = ModelContext(container)
            context.autosaveEnabled = false
            for index in 0..<5000 {
                let mac = String(format: "00:11:22:%02X:%02X:%02X", (index >> 16) & 0xFF, (index >> 8) & 0xFF, index & 0xFF)
                let row = SchemaV2.LocalDevice(ipAddress: "10.\(index / 65536).\((index / 256) % 256).\(index % 256)", macAddress: mac, vendor: "Acme")
                row.notes = index == 0 ? "Serial: BIG1" : nil
                context.insert(row)
            }
            try context.save()
        }
        let started = Date()
        let outcome = try MacPersistence.makeOutcome(storeURL: url, inMemory: false)
        let elapsed = Date().timeIntervalSince(started)
        #expect(!outcome.isDegraded, "fell back: \(outcome.recovery?.diagnosticText ?? "")")
        let context = ModelContext(outcome.store)
        #expect(try context.fetchCount(FetchDescriptor<LocalDevice>()) == 5000)
        #expect(try context.fetchCount(FetchDescriptor<LocalDevice>(predicate: #Predicate { $0.manufacturer == "Acme" })) == 5000,
                "the vendor rebuild ran on every row (Acme isn't the 00:11:22 prefix's maker)")
        #expect(elapsed < 60, "migrating 5,000 devices took \(elapsed) s")
        DeviceStoreMaintenance.runAtLaunch(on: outcome.store)
        #expect(try ModelContext(outcome.store).fetch(FetchDescriptor<LocalDevice>(predicate: #Predicate { $0.serialNumber != nil })).count == 1)
    }

    /// #594 PR2 adds no schema: a store PR1's build wrote (8b0e612f) opens as it is, every value kept.
    @Test("A store written by PR1 opens with every value and its device group kept")
    func pr1StoreOpens() throws {
        let (directory, url) = try copyFixture("v2.4-pr1-default")
        defer { try? FileManager.default.removeItem(at: directory) }
        let before = try StoreDump(url)
        let outcome = try MacPersistence.makeOutcome(storeURL: url, inMemory: false)
        #expect(!outcome.isDegraded, "fell back: \(outcome.recovery?.diagnosticText ?? "")")
        let rows = try ModelContext(outcome.store).fetch(FetchDescriptor<LocalDevice>())
        let devices = DeviceGroups.project(rows)
        #expect(rows.count == 4 && devices.count == 3)
        let studio = try #require(devices.first { $0.isGroup })
        #expect(studio.displayName == "Studio" && studio.members.count == 2)
        #expect(studio.primary.serialNumber == "C02XYZ123")
        withExtendedLifetime(outcome.store) {}
        #expect(try StoreDump(url, onlyColumns: before.columns) == before)
    }

    @Test("The V4 schema adds only optional LocalDevice fields to V3")
    func v4AddsOnlyOptionalFields() throws {
        let v3 = try #require(Schema(versionedSchema: SchemaV3.self).entities.first { $0.name == "LocalDevice" })
        let v4 = try #require(Schema(versionedSchema: SchemaV4.self).entities.first { $0.name == "LocalDevice" })
        let added = Set(v4.storedPropertiesByName.keys).subtracting(v3.storedPropertiesByName.keys)
        #expect(added == [
            "serialNumber", "serialSource", "deviceGroupID", "groupPrimaryID", "groupSource", "notSameAsIDs", "bonjourHost", "bonjourHostSeenAt"
        ])
        for name in added {
            let property = try #require(v4.storedPropertiesByName[name])
            #expect(property.isOptional, "\(name)")
        }
        #expect(Set(v3.storedPropertiesByName.keys).isSubset(of: v4.storedPropertiesByName.keys))
        #expect(SchemaV3.versionIdentifier != SchemaV4.versionIdentifier)
    }
}

private struct SavedLists: Hashable {
    let id: UUID
    let ports: [Int]?
    let services: [String]?
}

/// Writes a store as 2.2.2–2.2.3 did.
private enum OnlyV2Plan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] { [SchemaV2.self] }
    static var stages: [MigrationStage] { [] }
}

/// Opens a store only if it already is V3 (no stages), so the hash comparison is exact.
private enum OnlyV3Plan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] { [SchemaV3.self] }
    static var stages: [MigrationStage] { [] }
}

private final class V4FixtureToken {}
