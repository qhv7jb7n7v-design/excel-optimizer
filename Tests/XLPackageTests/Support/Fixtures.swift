import Foundation

/// Fixtures are read in place through `#filePath`: no SwiftPM resources needed.
enum Fixtures {
    static let root = URL(filePath: #filePath)
        .deletingLastPathComponent()  // Support
        .deletingLastPathComponent()  // XLPackageTests
        .deletingLastPathComponent()  // Tests
        .appending(path: "Fixtures")

    static func url(_ path: String) -> URL {
        root.appending(path: path)
    }

    /// Every file of one fixture folder, without `expected.json`, sorted by name.
    static func files(_ folder: String) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: url(folder), includingPropertiesForKeys: nil)
            .filter { !$0.lastPathComponent.hasPrefix(".") && $0.lastPathComponent != "expected.json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    static func all() throws -> [URL] {
        try ["F-01", "A-01", "A-02", "A-03"].flatMap { try files($0) }
    }
}

/// A file that exists for the duration of `body`.
func withTemporaryFile<Result>(_ bytes: [UInt8], _ body: (URL) throws -> Result) throws -> Result {
    let url = FileManager.default.temporaryDirectory.appending(path: "xlopt-test-\(UUID().uuidString)")
    try Data(bytes).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    return try body(url)
}
