import Testing
import Foundation
import NetMonitorCore
import SwiftData
@testable import NetMonitor_macOS

@Suite("Schema migration V4 → V5 (#953)", .serialized)
@MainActor
struct SchemaV5MigrationTests {
    struct ShippedFixture: Sendable {
        let name: String
        let devices: Int
        let targetID: String?
        let readingID: String?

        static let all = [
            Self(name: "v2.2-default", devices: 1, targetID: "33333333-3333-3333-3333-333333333333",
                 readingID: "3F770858-20C7-44E9-8033-02C3D07A790E"),
            Self(name: "v2.2.3-default", devices: 4, targetID: nil, readingID: nil),
            Self(name: "v2.3-default", devices: 3, targetID: "55555555-5555-5555-5555-555555555555",
                 readingID: "66666666-6666-6666-6666-666666666666"),
            Self(name: "v2.4-pr1-default", devices: 4, targetID: "55555555-5555-5555-5555-555555555555",
                 readingID: "66666666-6666-6666-6666-666666666666")
        ]
    }

    @Test(arguments: ShippedFixture.all)
    func shippedStoreKeepsEveryReadingAndLinkOnReopen(fixture: ShippedFixture) throws {
        try withStoreURL { url in
            try copyFixture(fixture.name, to: url)
            let linkedCount = fixture.readingID == nil ? 0 : 1

            // Releasing each container forces the second pass to reopen the migrated file.
            for _ in 0..<2 {
                let container = try open(url)
                let context = ModelContext(container)
                let readings = try context.fetch(FetchDescriptor<TargetMeasurement>())
                #expect(try context.fetchCount(FetchDescriptor<LocalDevice>()) == fixture.devices)
                #expect(try context.fetchCount(FetchDescriptor<NetworkTarget>()) == linkedCount)
                #expect(try context.fetchCount(FetchDescriptor<SessionRecord>()) == linkedCount)
                #expect(try context.fetchCount(FetchDescriptor<ConnectivityRecord>()) == linkedCount)
                #expect(readings.count == linkedCount)
                if let id = fixture.readingID {
                    let reading = try #require(readings.first)
                    #expect(reading.id == UUID(uuidString: id))
                    let targetID = try #require(fixture.targetID.flatMap { UUID(uuidString: $0) })
                    #expect(reading.target?.id == targetID)
                    #expect(reading.latency == 4.5)
                    #expect(reading.isReachable)
                }
            }
        }
    }

    @Test func frozenV4OpensTheShippedStoreWithoutAMigration() async throws {
        let url = try makeStoreURL()
        weak var held: ModelContainer?
        defer {
            if held == nil {
                try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
            }
        }
        try copyFixture("v2.4-pr1-default", to: url)
        let before = try StoreDump(url)
        try autoreleasepool {
            let schema = Schema(versionedSchema: SchemaV4.self)
            let container = try ModelContainer(
                for: schema, migrationPlan: OnlyV4Plan.self,
                configurations: [ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none)]
            )
            held = container
            let context = ModelContext(container)
            // Check that the frozen models open the file without loading the bidirectional
            // object graph. StoreDump verifies the persisted reading and target reference below.
            #expect(try context.fetchCount(FetchDescriptor<SchemaV4.NetworkTarget>()) == 1)
            #expect(try context.fetchCount(FetchDescriptor<SchemaV4.TargetMeasurement>()) == 1)
            #expect(try context.fetchCount(FetchDescriptor<SchemaV4.LocalDevice>()) == 4)
        }
        for _ in 0..<100 where held != nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(held == nil, "The frozen store must close before its files are removed")
        #expect(try StoreDump(url) == before)
    }

    @Test(arguments: [1, 2, 3, 4])
    func seededStoreKeepsDistinctTargetLinksAndAnUnattachedReading(version: Int) throws {
        try withStoreURL { url in
            let expected = try seed(version, at: url)
            for _ in 0..<2 {
                let container = try open(url)
                let context = ModelContext(container)
                let readings = try context.fetch(FetchDescriptor<TargetMeasurement>())
                let actual = readings.map {
                    Reading(id: $0.id, targetID: $0.target?.id, timestamp: $0.timestamp, latency: $0.latency,
                            reachable: $0.isReachable, errorMessage: $0.errorMessage)
                }
                #expect(try context.fetchCount(FetchDescriptor<NetworkTarget>()) == 2)
                #expect(readings.count == 7)
                #expect(Set(actual) == expected)
            }
        }
    }

    @Test func v5RemovesTheTargetListOnly() throws {
        let v4 = Schema(versionedSchema: SchemaV4.self)
        let v5 = Schema(versionedSchema: SchemaV5.self)
        let v4Target = try #require(v4.entities.first { $0.name == "NetworkTarget" })
        let v5Target = try #require(v5.entities.first { $0.name == "NetworkTarget" })
        let reading = try #require(v5.entities.first { $0.name == "TargetMeasurement" })
        #expect(v4Target.storedPropertiesByName["measurements"] != nil)
        #expect(Set(v5Target.storedPropertiesByName.keys) == Set(v4Target.storedPropertiesByName.keys).subtracting(["measurements"]))
        #expect(reading.storedPropertiesByName["target"]?.isOptional == true)
    }

    private struct Reading: Hashable {
        let id: UUID
        let targetID: UUID?
        let timestamp: Date
        let latency: Double?
        let reachable: Bool
        let errorMessage: String?
    }

    private func seed(_ version: Int, at url: URL) throws -> Set<Reading> {
        let versions: [any VersionedSchema.Type] = [SchemaV1.self, SchemaV2.self, SchemaV3.self, SchemaV4.self]
        let schema = Schema(versionedSchema: versions[version - 1])
        let container = try ModelContainer(for: schema, configurations: [
            ModelConfiguration(schema: schema, url: url, cloudKitDatabase: .none)
        ])
        let context = ModelContext(container)

        let targets = [UUID(), UUID()]
        // A plain loop: Swift 6.2.4 can't type-check this as one expression in time.
        var expected: [Reading] = []
        for index in 0..<7 {
            let failed = index == 5
            let targetID: UUID? = index == 6 ? nil : targets[index / 3]
            let latency: Double? = failed ? nil : Double(index) + 0.5
            let message: String? = failed ? "Fixture timeout" : nil
            let timestamp = Date(timeIntervalSinceReferenceDate: Double(1_000 + index))
            expected.append(Reading(
                id: UUID(), targetID: targetID, timestamp: timestamp, latency: latency, reachable: !failed, errorMessage: message
            ))
        }
        switch version {
        case 1:
            try write(expected, targets: targets, in: context) { id, name in
                SchemaV1.NetworkTarget(id: id, name: name, host: "fixture.invalid", targetProtocol: .icmp)
            } reading: {
                let row = SchemaV1.TargetMeasurement(id: $0.id, timestamp: $0.timestamp, latency: $0.latency, isReachable: $0.reachable)
                row.target = $1
                row.errorMessage = $0.errorMessage
                return row
            }
        case 2:
            try write(expected, targets: targets, in: context) { id, name in
                SchemaV2.NetworkTarget(id: id, name: name, host: "fixture.invalid", targetProtocol: .icmp)
            } reading: {
                let row = SchemaV2.TargetMeasurement(id: $0.id, timestamp: $0.timestamp, latency: $0.latency, isReachable: $0.reachable)
                row.target = $1
                row.errorMessage = $0.errorMessage
                return row
            }
        case 3:
            try write(expected, targets: targets, in: context) { id, name in
                SchemaV3.NetworkTarget(id: id, name: name, host: "fixture.invalid", targetProtocol: .icmp)
            } reading: {
                let row = SchemaV3.TargetMeasurement(id: $0.id, timestamp: $0.timestamp, latency: $0.latency, isReachable: $0.reachable)
                row.target = $1
                row.errorMessage = $0.errorMessage
                return row
            }
        default:
            try write(expected, targets: targets, in: context) { id, name in
                SchemaV4.NetworkTarget(id: id, name: name, host: "fixture.invalid", targetProtocol: .icmp)
            } reading: {
                let row = SchemaV4.TargetMeasurement(id: $0.id, timestamp: $0.timestamp, latency: $0.latency, isReachable: $0.reachable)
                row.target = $1
                row.errorMessage = $0.errorMessage
                return row
            }
        }
        return Set(expected)
    }

    private func write<Target: PersistentModel>(
        _ readings: [Reading], targets: [UUID], in context: ModelContext,
        target: (UUID, String) -> Target, reading: (Reading, Target?) -> some PersistentModel
    ) throws {
        var models: [UUID: Target] = [:]
        for (index, id) in targets.enumerated() {
            let model = target(id, "Fixture \(index)")
            context.insert(model)
            models[id] = model
        }
        for data in readings {
            context.insert(reading(data, data.targetID.flatMap { models[$0] }))
        }
        try context.save()
    }

    private func makeStoreURL() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appending(path: "netmonitor-v5-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appending(path: "default.store")
    }

    private func withStoreURL(_ run: (URL) throws -> Void) throws {
        let url = try makeStoreURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try run(url)
    }

    private func copyFixture(_ name: String, to url: URL) throws {
        let file = try #require(Bundle(for: V5FixtureToken.self).url(forResource: name, withExtension: "store"))
        try FileManager.default.copyItem(at: file, to: url)
    }

    private func open(_ url: URL) throws -> ModelContainer {
        let outcome = try MacPersistence.makeOutcome(storeURL: url, inMemory: false)
        try #require(!outcome.isDegraded, "The migrated store must open on disk")
        return outcome.store
    }
}

private enum OnlyV4Plan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] { [SchemaV4.self] }
    static var stages: [MigrationStage] { [] }
}

private final class V5FixtureToken {}
