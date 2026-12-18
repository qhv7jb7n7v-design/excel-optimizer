import Crypto
import Foundation
import Testing
import XLModules

// G3 (design 1.8, 3.1): the full report, with the modules of release 0.1, over every fixture.
// The goldens are in Tests/Fixtures/Report/full/<set>/<fixture>.json. XLModules builds on macOS only (ADR-0004),
// so the test lives here and not in XLCoreTests. XLModulesTests cannot see the support code of XLCoreTests:
// `expectFullGolden` repeats the rules of `expectGolden` there, including the list of rewritten goldens.

private let sets = ["F-01", "A-01", "A-02", "A-03"]
private let updating = ProcessInfo.processInfo.environment["XLOPT_UPDATE_GOLDEN"] == "1"

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

/// Same key as the tests of XLCoreTests: only tests may build a redaction with a fixed key.
private func fullReport(_ fixture: String) async throws -> Data {
    let runner = AnalysisRunner(analyzers: ModuleCatalog.release01, limits: ReadLimits(), log: SilentLog())
    let result = try await runner.run(Fixtures.url(fixture))
    let redaction = Redaction(profile: .userJSON, key: SymmetricKey(data: Data(repeating: 7, count: 32)))
    let report = AnalysisReport(
        snapshot: result.snapshot, file: result.file, profile: .userJSON, corpusKeyID: "00000000",
        xloptVersion: "0.0.0-test")
    return try ReportExport.encode(report, redaction: redaction)
}

private func expectFullGolden(_ data: Data, _ path: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
    let url = Fixtures.url("Report/full/\(path)")
    let environment = ProcessInfo.processInfo.environment
    if updating {
        guard environment["CI"] != "true" else {
            Issue.record("XLOPT_UPDATE_GOLDEN is set in CI", sourceLocation: sourceLocation)
            return
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if (try? Data(contentsOf: url)) != data {
            try data.write(to: url)
            print("golden updated: Report/full/\(path)")
        }
    }
    let expected = try Data(contentsOf: url)
    #expect(
        String(decoding: data, as: UTF8.self) == String(decoding: expected, as: UTF8.self), "golden full/\(path)",
        sourceLocation: sourceLocation)
}

@Suite struct ReportFullGoldenTests {
    @Test(arguments: try sets.flatMap { set in try Fixtures.files(set).map { "\(set)/\($0.lastPathComponent)" } })
    func fullReportGolden(fixture: String) async throws {
        try expectFullGolden(try await fullReport(fixture), "\(fixture).json")
    }

    /// Off while the goldens are being written: the tests run in parallel.
    @Test(.disabled(if: updating), arguments: sets)
    func noFullGoldenOutlivesItsFixture(set: String) throws {
        let fixtures = try Fixtures.files(set).map { "\($0.lastPathComponent).json" }
        #expect(try Fixtures.files("Report/full/\(set)").map(\.lastPathComponent) == fixtures)
    }
}
