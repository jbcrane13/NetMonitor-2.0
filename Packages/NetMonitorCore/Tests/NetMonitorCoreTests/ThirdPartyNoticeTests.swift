import Foundation
import Testing
@testable import NetMonitorCore

/// #716: every package the apps ship carries its licence notice.
@Suite("Third-party notices")
struct ThirdPartyNoticeTests {
    private struct Resolved: Decodable {
        struct Pin: Decodable {
            struct State: Decodable { let version: String }
            let identity: String
            let state: State
        }

        let pins: [Pin]
    }

    /// A new, dropped or updated package fails here until its notice is checked against it. The
    /// apps resolve from the Xcode workspace's lockfile, `swift test` from the package's own.
    @Test(arguments: [
        "Packages/NetMonitorCore/Package.resolved",
        "NetMonitor-2.0.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
    ])
    func thereIsOneNoticeForEveryPinnedPackage(lockfile: String) throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 1 ... 5 {
            root.deleteLastPathComponent()
        }
        let file = root.appendingPathComponent(lockfile)
        let pins = try JSONDecoder().decode(Resolved.self, from: Data(contentsOf: file)).pins
        try #require(!pins.isEmpty)

        let pinned = Set(pins.map { "\($0.identity) \($0.state.version)" })
        let noticed = Set(ThirdPartyNotice.all.map { "\($0.id) \($0.version)" })

        #expect(noticed == pinned)
    }

    @Test(arguments: [
        ("zipfoundation", [
            "Copyright (c) 2017-2026 Thomas Zoechling (https://www.peakstep.com)",
            "The above copyright notice and this permission notice shall be included"
        ]),
        ("sentry-cocoa", [
            "Copyright (c) 2015 Sentry", "Copyright (c) 2012 Karl Stenerud", "Copyright (c) 2019 YANDEX LLC",
            "Copyright (c) 2013, Facebook, Inc.", "APPLE PUBLIC SOURCE LICENSE"
        ])
    ])
    func theFullTextIsBundled(id: String, lines: [String]) throws {
        let notice = try #require(ThirdPartyNotice.all.first { $0.id == id })
        let text = notice.text

        for line in lines {
            #expect(text.contains(line), "\(id) lacks: \(line)")
        }
    }
}
