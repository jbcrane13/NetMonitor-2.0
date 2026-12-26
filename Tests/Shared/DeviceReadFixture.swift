import Testing
import Foundation
import NetMonitorCore
import SwiftData
import os

enum DeviceReadFixtureError: Error { case unavailable, missingSchema }

final class DeviceReadFaults: Sendable {
    enum Mode: Sendable { case none, unassigned, all }

    struct State: Sendable {
        var mode = Mode.none
        var succeeded = 0
        var failed = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var mode: Mode {
        get { state.withLock { $0.mode } }
        set { state.withLock { $0.mode = newValue } }
    }

    var counts: State { state.withLock { $0 } }

    func beginFetch(unassigned: Bool) throws {
        let failed = state.withLock { state in
            let fails = state.mode == .all || (state.mode == .unassigned && unassigned)
            if fails { state.failed += 1 } else { state.succeeded += 1 }
            return fails
        }
        if failed { throw DeviceReadFixtureError.unavailable }
    }
}

@MainActor
enum DeviceReadFixture {
    static func corruptedContext(network: UUID? = nil) throws -> ModelContext {
        let schema = Schema([LocalDevice.self])
        let directory = FileManager.default.temporaryDirectory.appending(path: "devices-fetch-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let configuration = ModelConfiguration(schema: schema, url: directory.appending(path: "devices.store"), cloudKitDatabase: .none)
        let store = try ModelContainer(for: schema, configurations: [configuration])
        HostedPageStores.keep(store)
        let context = store.mainContext
        context.insert(LocalDevice(ipAddress: "192.0.2.7", macAddress: "02:00:00:00:00:07", networkProfileID: network))
        try context.save()

        // Corrupt only the new fixture, keeping the inode to make it unreadable rather than absent.
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            try Data("corrupted SwiftData fixture".utf8).write(to: file)
        }
        let failed = ModelContext(store)
        do {
            _ = try DeviceGroups.recentDevices(in: .network(network, else: .withoutNetwork), limit: 500, in: failed)
            Issue.record("Fixture fetch returned without throwing")
        } catch let error as NSError {
            print("DEVICE FETCH FIXTURE: \(error.domain) \(error.code)")
        }
        return failed
    }

    static func makeContainer(network: UUID?, faults: DeviceReadFaults) throws -> ModelContainer {
        let schema = Schema([LocalDevice.self])
        let configuration = DeviceReadConfiguration(schema: schema, network: network, faults: faults)
        let store = try ModelContainer(for: schema, configurations: [configuration])
        HostedPageStores.keep(store)
        return store
    }
}

private struct DeviceReadConfiguration: DataStoreConfiguration {
    typealias Store = DeviceReadStore

    let name = UUID().uuidString
    var schema: Schema?
    let network: UUID?
    let faults: DeviceReadFaults

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.name == rhs.name }
    func hash(into hasher: inout Hasher) { hasher.combine(name) }
    func validate() throws {
        guard schema != nil else { throw DeviceReadFixtureError.missingSchema }
    }
}

/// Test-owned SwiftData store whose seeded rows all belong to one network. The real ModelContext
/// executes the reader's FetchDescriptor for each scope, even when this store refuses one scope.
private final class DeviceReadStore: DataStore {
    let configuration: DeviceReadConfiguration
    let schema: Schema
    var identifier: String { configuration.name }

    private let rows = OSAllocatedUnfairLock(initialState: [PersistentIdentifier: DefaultSnapshot]())

    init(_ configuration: DeviceReadConfiguration, migrationPlan _: (any SchemaMigrationPlan.Type)?) throws {
        guard let schema = configuration.schema else { throw DeviceReadFixtureError.missingSchema }
        self.configuration = configuration
        self.schema = schema
    }

    func fetch<T>(_ request: DataStoreFetchRequest<T>) throws -> DataStoreFetchResult<T, DefaultSnapshot> {
        let predicate = request.descriptor.predicate as? Predicate<LocalDevice>
        let probe = LocalDevice(ipAddress: "192.0.2.9", macAddress: "02:00:00:00:00:09")
        try configuration.faults.beginFetch(unassigned: predicate?.evaluate(probe) ?? false)
        probe.networkProfileID = configuration.network
        let includesNetwork = try predicate?.evaluate(probe) ?? true
        return DataStoreFetchResult(
            descriptor: request.descriptor, fetchedSnapshots: includesNetwork ? rows.withLock { Array($0.values) } : []
        )
    }

    func erase() throws { rows.withLock { $0.removeAll() } }

    func fetchCount(_ request: DataStoreFetchRequest<some PersistentModel>) throws -> Int {
        try fetch(request).fetchedSnapshots.count
    }

    func fetchIdentifiers(_ request: DataStoreFetchRequest<some PersistentModel>) throws -> [PersistentIdentifier] {
        try fetch(request).fetchedSnapshots.map(\.persistentIdentifier)
    }

    func save(_ request: DataStoreSaveChangesRequest<DefaultSnapshot>) throws -> DataStoreSaveChangesResult<DefaultSnapshot> {
        let storeID = identifier
        let remapped = try rows.withLock { rows in
            var remapped: [PersistentIdentifier: PersistentIdentifier] = [:]
            for snapshot in request.deleted { rows.removeValue(forKey: snapshot.persistentIdentifier) }
            for snapshot in request.updated { rows[snapshot.persistentIdentifier] = snapshot }
            for snapshot in request.inserted {
                let temporaryID = snapshot.persistentIdentifier
                let id = try PersistentIdentifier.identifier(
                    for: storeID, entityName: temporaryID.entityName, primaryKey: UUID().uuidString
                )
                remapped[temporaryID] = id
                rows[id] = snapshot.copy(persistentIdentifier: id)
            }
            return remapped
        }
        return DataStoreSaveChangesResult(for: storeID, remappedIdentifiers: remapped)
    }

    func initializeState(for _: EditingState) {}
    func invalidateState(for _: EditingState) {}

    func cachedSnapshots(
        for persistentIdentifiers: [PersistentIdentifier], editingState _: EditingState
    ) throws -> [PersistentIdentifier: DefaultSnapshot] {
        rows.withLock { rows in
            rows.filter { persistentIdentifiers.contains($0.key) }
        }
    }
}
