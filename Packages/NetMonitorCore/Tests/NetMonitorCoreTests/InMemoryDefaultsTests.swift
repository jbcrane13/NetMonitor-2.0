import Foundation
import Testing

@Suite("Settings kept in memory (#1144)")
struct InMemoryDefaultsTests {
    /// Not in any real settings, so a value that reaches them is seen, and removed again.
    private let key = "InMemoryDefaultsTests.\(UUID().uuidString)"

    @Test func eachKindOfValueComesBackAndNoneReachesTheRealSettings() {
        let defaults = InMemoryDefaults()
        defer { UserDefaults.standard.removeObject(forKey: key) }
        func saves(_ matches: Bool, line: Int = #line) {
            #expect(matches, "line \(line)")
            #expect(UserDefaults.standard.object(forKey: key) == nil, "line \(line)")
        }
        defaults.set(Data([1, 2]), forKey: key)
        saves(defaults.data(forKey: key) == Data([1, 2]))
        defaults.set("text", forKey: key)
        saves(defaults.string(forKey: key) == "text")
        defaults.set(true, forKey: key)
        saves(defaults.bool(forKey: key))
        defaults.set(7, forKey: key)
        saves(defaults.integer(forKey: key) == 7)
        defaults.set(1.5, forKey: key)
        saves(defaults.double(forKey: key) == 1.5)
        defaults.set(["a", "b"], forKey: key)
        saves(defaults.stringArray(forKey: key) == ["a", "b"])
        defaults.set(["a": "b"], forKey: key)
        saves(defaults.dictionary(forKey: key) as? [String: String] == ["a": "b"])
    }

    @Test func aValueIsInItsOwnStoreUntilRemovedOrCleared() {
        let defaults = InMemoryDefaults()
        defaults.set(1, forKey: key)
        #expect(InMemoryDefaults().object(forKey: key) == nil, "another store")
        defaults.removeObject(forKey: key)
        #expect(defaults.object(forKey: key) == nil)
        defaults.set(1, forKey: key)
        defaults.removePersistentDomain(forName: key)
        #expect(defaults.object(forKey: key) == nil)
    }

    @Test func aValueTheRealSettingsRefuseIsReportedAndNotKept() {
        let defaults = InMemoryDefaults()
        withKnownIssue { defaults.set(UUID(), forKey: key) }
        #expect(defaults.object(forKey: key) == nil)
    }
}
