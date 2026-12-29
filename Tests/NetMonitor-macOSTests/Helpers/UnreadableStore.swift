import Foundation

/// The files of a SwiftData store, which a test can make unreadable and put back (#949, #1013).
struct UnreadableStore {
    private let files: [URL]
    private var saved: [URL: Data] = [:]

    init(at url: URL) {
        files = ["", "-wal", "-shm"].map { URL(filePath: url.path(percentEncoded: false) + $0) }
    }

    /// Junk over the store, its log and its index, in place, so the open connection meets it.
    mutating func damage() throws {
        for file in files {
            let bytes = try Data(contentsOf: file)
            saved[file] = bytes
            try overwrite(file, with: Data(repeating: 0x5A, count: bytes.count))
        }
    }

    mutating func restore() throws {
        for (file, bytes) in saved {
            try overwrite(file, with: bytes)
        }
        saved = [:]
    }

    /// Deletes the files, for a test's teardown.
    func remove() {
        for file in files {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private func overwrite(_ file: URL, with bytes: Data) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.write(contentsOf: bytes)
        try handle.truncate(atOffset: UInt64(bytes.count))
    }
}
