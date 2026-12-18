import Foundation
import Testing

/// Compares with `Tests/Fixtures/Report/<path>`. `XLOPT_UPDATE_GOLDEN=1` rewrites it, on a developer's Mac only.
func expectGolden(_ data: Data, _ path: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
    let url = Fixtures.url("Report/\(path)")
    let environment = ProcessInfo.processInfo.environment
    if environment["XLOPT_UPDATE_GOLDEN"] == "1" {
        guard environment["CI"] != "true" else {
            Issue.record("XLOPT_UPDATE_GOLDEN is set in CI", sourceLocation: sourceLocation)
            return
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Only a file that really differs is rewritten and listed (design 1.8, 3.4.1).
        if (try? Data(contentsOf: url)) != data {
            try data.write(to: url)
            print("golden updated: Report/\(path)")
        }
    }
    let expected = try Data(contentsOf: url)
    #expect(
        String(decoding: data, as: UTF8.self) == String(decoding: expected, as: UTF8.self), "golden \(path)",
        sourceLocation: sourceLocation)
}
