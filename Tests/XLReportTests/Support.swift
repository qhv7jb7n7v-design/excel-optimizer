import Foundation
import XLReport

enum Fixtures {
    static let root = URL(filePath: #filePath)
        .deletingLastPathComponent()  // XLReportTests
        .deletingLastPathComponent()  // Tests
        .appending(path: "Fixtures")

    static func url(_ path: String) -> URL {
        root.appending(path: path)
    }

    static func files(_ folder: String) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: url(folder), includingPropertiesForKeys: nil)
            .filter { !$0.lastPathComponent.hasPrefix(".") && $0.lastPathComponent != "expected.json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}

struct QuietLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}
