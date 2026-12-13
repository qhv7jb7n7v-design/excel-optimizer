import Foundation
import Testing

@testable import XLCore

private let sets = ["F-01", "A-01", "A-02", "A-03"]

private func report(
    _ fixture: String, analyzers: [any Analyzer] = [], profile: ExportProfile = .userJSON
) async throws -> Data {
    let runner = AnalysisRunner(analyzers: analyzers, limits: ReadLimits(), log: QuietLog())
    let result = try await runner.run(Fixtures.url(fixture))
    let redaction = testRedaction(profile)
    let report = AnalysisReport(
        snapshot: result.snapshot, file: result.file, profile: profile, corpusKeyID: "00000000",
        xloptVersion: "0.0.0-test")
    return try ReportExport.encode(report, redaction: redaction)
}

private let stubFixture = "A-01/pos_shared_image.xlsx"

private func stubReport(_ profile: ExportProfile) async throws -> Data {
    try await report(stubFixture, analyzers: [FullStub(), FailingStub()], profile: profile)
}

/// Design 1.5 §6. The verdicts themselves are checked against the Python references by the tests of 1.4;
/// these goldens hold the shape of the output, byte for byte on macOS and Linux.
@Suite struct ReportGoldenTests {
    /// G1: the report of Preflight alone.
    @Test(arguments: try sets.flatMap { set in try Fixtures.files(set).map { "\(set)/\($0.lastPathComponent)" } })
    func preflightReport(fixture: String) async throws {
        try expectGolden(try await report(fixture), "\(fixture).json")
    }

    /// Off while the goldens are being written: the tests run in parallel.
    @Test(.disabled(if: ProcessInfo.processInfo.environment["XLOPT_UPDATE_GOLDEN"] == "1"), arguments: sets)
    func noGoldenOutlivesItsFixture(set: String) throws {
        let fixtures = try Fixtures.files(set).map { "\($0.lastPathComponent).json" }
        #expect(try Fixtures.files("Report/\(set)").map(\.lastPathComponent) == fixtures)
    }

    /// G2: modules, sensitive values and a failure.
    @Test(arguments: [ExportProfile.userJSON, .corpus])
    func stubReportGolden(profile: ExportProfile) async throws {
        try expectGolden(try await stubReport(profile), "stub-\(profile.rawValue).json")
    }

    /// Two processes hash with different seeds: an order that came from a set or a dictionary would differ.
    @Test func theBytesDoNotDependOnTheHashSeed() async throws {
        func child() async throws -> (seed: Substring, report: Substring) {
            let result = try #require(
                await #expect(processExitsWith: .success, observing: [\.standardOutputContent]) {
                    let report = try await stubReport(.corpus)
                    var output = Data("\("xlopt".hashValue)\u{1E}".utf8)
                    output.append(report)
                    output.append(0x1E)
                    try FileHandle.standardOutput.write(contentsOf: output)
                })
            let parts = String(decoding: result.standardOutputContent, as: UTF8.self)
                .split(separator: "\u{1E}", omittingEmptySubsequences: false)
            try #require(parts.count >= 3)
            return (parts[0], parts[1])
        }
        let first = try await child()
        let second = try await child()
        #expect(first.seed != second.seed, "both processes hash alike: is SWIFT_DETERMINISTIC_HASHING set?")
        #expect(first.report == second.report)
        #expect(first.report.hasPrefix("{"))
    }
}
