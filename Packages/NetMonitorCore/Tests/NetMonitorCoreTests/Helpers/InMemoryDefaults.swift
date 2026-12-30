import Foundation
import Testing

/// Settings that never reach the disk: a real suite leaves a file behind, also once it is removed (#1144).
/// One object is one suite. It doesn't cover `register(defaults:)` or send `UserDefaults.didChangeNotification`.
final class InMemoryDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    override func object(forKey key: String) -> Any? {
        lock.withLock { values[key] }
    }

    override func set(_ value: Any?, forKey key: String) {
        if let value, !PropertyListSerialization.propertyList(value, isValidFor: .binary) {
            Issue.record("UserDefaults can't save a \(type(of: value))")
            return
        }
        lock.withLock { values[key] = value }
    }

    override func removeObject(forKey key: String) {
        lock.withLock { values[key] = nil }
    }

    /// Clears this store, whatever the name.
    override func removePersistentDomain(forName _: String) {
        lock.withLock { values = [:] }
    }
}
