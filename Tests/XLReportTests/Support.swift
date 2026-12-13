import Crypto
import Foundation
import Testing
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

/// 32 fixed bytes, for goldens only.
func testRedaction(_ profile: ExportProfile) -> Redaction {
    Redaction(profile: profile, key: SymmetricKey(data: Data(repeating: 7, count: 32)))
}

/// Compares with `Tests/Fixtures/Report/<path>`. `XLOPT_UPDATE_GOLDEN=1` rewrites it, on a developer's Mac only.
func expectGolden(_ text: String, _ path: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
    let url = Fixtures.url("Report/\(path)")
    let environment = ProcessInfo.processInfo.environment
    if environment["XLOPT_UPDATE_GOLDEN"] == "1" {
        guard environment["CI"] != "true" else {
            Issue.record("XLOPT_UPDATE_GOLDEN is set in CI", sourceLocation: sourceLocation)
            return
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
    let expected = String(decoding: try Data(contentsOf: url), as: UTF8.self)
    #expect(text == expected, "golden \(path)", sourceLocation: sourceLocation)
}
