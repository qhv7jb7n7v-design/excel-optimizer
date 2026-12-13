import Foundation

/// Fixtures are read in place through `#filePath`: no SwiftPM resources needed.
enum Fixtures {
    static let root = URL(filePath: #filePath)
        .deletingLastPathComponent()  // Support
        .deletingLastPathComponent()  // XLModulesTests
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
}
