import Foundation

/// The licence notices of the packages both apps ship (#716). The texts are copied byte for byte
/// from the pinned versions; a test holds this list to `Package.resolved`.
public struct ThirdPartyNotice: Identifiable, Sendable {
    /// The package's identity in `Package.resolved`.
    public let id: String
    public let name: String
    public let version: String
    public let license: String
    public let copyright: String
    private let files: [String]

    /// The full notice, as the package's licence files have it.
    public var text: String {
        files.compactMap { file in
            Bundle.module.url(forResource: file, withExtension: "txt", subdirectory: "Licenses")
                .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        }
        .joined(separator: "\n\n")
    }

    /// `text` split at blank lines, so a screen can lay a long notice out lazily.
    public var paragraphs: [String] {
        text.components(separatedBy: "\n\n")
    }

    public static let all = [
        ThirdPartyNotice(
            id: "sentry-cocoa", name: "Sentry", version: "9.35.0", license: "MIT and third-party licenses",
            copyright: "Copyright (c) 2015 Sentry", files: ["Sentry", "Sentry-ThirdParty"]
        ),
        ThirdPartyNotice(
            id: "zipfoundation", name: "ZIPFoundation", version: "0.9.21", license: "MIT License",
            copyright: "Copyright (c) 2017-2026 Thomas Zoechling (https://www.peakstep.com)", files: ["ZIPFoundation"]
        )
    ]
}
