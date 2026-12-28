import NetMonitorCore
import SwiftData

/// The current schema: the live models. Removes `NetworkTarget.measurements` (#953): every save
/// that touched the list cost time for the target's whole history. A measurement keeps its
/// `target`, a lightweight migration.
enum SchemaV5: VersionedSchema {
    static let versionIdentifier = Schema.Version(5, 0, 0)

    static var models: [any PersistentModel.Type] {
        [
            NetMonitorCore.NetworkTarget.self,
            NetMonitorCore.TargetMeasurement.self,
            NetMonitorCore.LocalDevice.self,
            NetMonitorCore.SessionRecord.self,
            NetMonitorCore.ConnectivityRecord.self
        ]
    }
}
