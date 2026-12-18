import Crypto
import Foundation
import Testing
import XLCore
import XLModules
import XLReport

// G4 (design 1.8, 3.2): reports of the open workbooks in Tests/Corpus/public (MIT and Apache-2.0, see
// docs/licensing.md). For every workbook: the JSON report golden in Tests/Fixtures/Report/corpus/<path>.json, the
// Markdown report in Russian and English renders with words for every key, the workbook is the same byte for byte
// after the run, and the verdict and the exit code of `xlopt analyze` are the ones in `expected`.
// XLModules builds on macOS only (ADR-0004), so this runs in the macOS job of CI.

private let updating = ProcessInfo.processInfo.environment["XLOPT_UPDATE_GOLDEN"] == "1"

private let corpusRoot = Fixtures.root.deletingLastPathComponent().appending(path: "Corpus/public")

/// The verdict and the exit code `xlopt analyze` gives (0 analysed, 2 refused, 3 a module failed).
private struct Expectation: Sendable, CustomTestStringConvertible {
    let path: String
    let verdict: DisplayVerdict
    let exitCode: Int32
    var testDescription: String { path }
}

private func book(_ path: String, _ verdict: DisplayVerdict, _ exitCode: Int32 = 0) -> Expectation {
    Expectation(path: path, verdict: verdict, exitCode: exitCode)
}

/// Every workbook of the folder, and nothing else: `everyWorkbookHasAnExpectation` keeps the two in step.
private let expected: [Expectation] = [
    book("calamine/cfb_difat_oom.xls", .corrupted, 2),
    book("calamine/chart_sheet_range.xlsx", .supported),
    book("calamine/errors.xlsx", .supported),
    book("calamine/issues.xlsb", .packageOnly),
    book("calamine/macro_sheets.xlsb", .packageOnly),
    book("calamine/password_protected.xlsx", .encrypted, 2),
    book("calamine/picture_richdata.xlsx", .supported),
    book("calamine/pivots.xlsx", .supported),
    book("calamine/too_small.xls", .notSpreadsheet, 2),
    book("calamine/vba.xlsm", .supported),
    book("calamine/zip_local_header_mismatch.xlsx", .corrupted, 2),
    book("closedxml/Other/Cubes/CubeFromRange-Input.xlsx", .supported),
    book("closedxml/Other/GoogleSheets/file1.xlsx", .supported),
    book("closedxml/TryToLoad/AllShapes.xlsx", .supported),
    book("closedxml/TryToLoad/DialogSheet.xlsx", .supported),
    book("closedxml/TryToLoad/FileWithButton.xlsm", .supported),
    book("poi/SampleSS.strict.xlsx", .supported),
    book("poi/Simple.xlsb", .packageOnly),
    book("poi/SimpleStrict.xlsx", .supported),
    book("poi/duplicate-filename.xlsx", .corrupted, 2),
    book("poi/poc-shared-strings.xlsx", .supported),
    book("poi/poc-xmlbomb.xlsx", .supported),
    book("poi/test.xltx", .supported),
    book("poi/xmldsign/hello-world-signed.xlsx", .supported),
]

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

/// Paths under `root` of every regular file with one of the extensions, sorted.
private func files(under root: URL, extensions: Set<String>) throws -> [String] {
    let base = root.standardizedFileURL.path(percentEncoded: false)
    guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])
    else { return [] }
    var paths: [String] = []
    for case let url as URL in walker where extensions.contains(url.pathExtension.lowercased()) {
        let path = url.standardizedFileURL.path(percentEncoded: false)
        guard path.hasPrefix(base) else { continue }
        paths.append(String(path.dropFirst(base.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/")))
    }
    return paths.sorted()
}

private func sha256(_ url: URL) throws -> String {
    SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
}

/// The rules of `expectGolden` in XLCoreTests, which this target cannot see: rewrite only with
/// XLOPT_UPDATE_GOLDEN=1, never in CI, and only a file that really differs (design 1.8, 3.4).
private func expectCorpusGolden(
    _ data: Data, _ path: String, sourceLocation: SourceLocation = #_sourceLocation
) throws {
    let url = Fixtures.url("Report/corpus/\(path)")
    if updating {
        guard ProcessInfo.processInfo.environment["CI"] != "true" else {
            Issue.record("XLOPT_UPDATE_GOLDEN is set in CI", sourceLocation: sourceLocation)
            return
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if (try? Data(contentsOf: url)) != data {
            try data.write(to: url)
            print("golden updated: Report/corpus/\(path)")
        }
    }
    let expected = try Data(contentsOf: url)
    #expect(
        String(decoding: data, as: UTF8.self) == String(decoding: expected, as: UTF8.self), "golden corpus/\(path)",
        sourceLocation: sourceLocation)
}

@Suite struct PublicCorpusGoldenTests {
    private static let extensions: Set<String> = ["xlsx", "xlsm", "xlsb", "xltx", "xltm", "xlam", "xls"]

    @Test(arguments: expected)
    fileprivate func reportOfTheWorkbook(_ book: Expectation) async throws {
        let url = corpusRoot.appending(path: book.path)
        let before = try sha256(url)
        let runner = AnalysisRunner(analyzers: ModuleCatalog.release01, limits: ReadLimits(), log: SilentLog())
        let result = try await runner.run(url)
        #expect(try sha256(url) == before, "the workbook changed")

        let snapshot = result.snapshot
        #expect(snapshot.policy.displayVerdict == book.verdict)
        let failed = snapshot.modules.contains { if case .failed = $0.status { true } else { false } }
        let exitCode: Int32 = !snapshot.policy.canAnalyze ? 2 : failed ? 3 : 0
        #expect(exitCode == book.exitCode)
        if book.exitCode == 2 {
            #expect(snapshot.modules.isEmpty)
            #expect(snapshot.preflightFindings.map(\.code.rawValue) == ["F-01.formatRejected"])
        }

        // the same key as the other goldens: only tests may build a redaction with a fixed key
        let redaction = Redaction(profile: .userJSON, key: SymmetricKey(data: Data(repeating: 7, count: 32)))
        let report = AnalysisReport(
            snapshot: snapshot, file: result.file, profile: .userJSON, corpusKeyID: "00000000",
            xloptVersion: "0.0.0-test")
        try expectCorpusGolden(try ReportExport.encode(report, redaction: redaction), "\(book.path).json")

        for language in ReportLanguage.allCases {
            let markdown = MarkdownRenderer(language: language, sections: ReportSections.release01)
                .render(report, redaction: redaction)
            #expect(markdown.hasPrefix("# "), "\(language)")
            #expect(!markdown.contains("finding."), "\(language): a finding without words")
            #expect(!markdown.contains("md."), "\(language): a key without words")
        }
    }

    @Test func everyWorkbookHasAnExpectation() throws {
        #expect(try files(under: corpusRoot, extensions: Self.extensions) == expected.map(\.path))
    }

    /// Off while the goldens are being written: the tests run in parallel.
    @Test(.disabled(if: updating)) func noGoldenOutlivesItsWorkbook() throws {
        let goldens = try files(under: Fixtures.url("Report/corpus"), extensions: ["json"])
        #expect(goldens == expected.map { "\($0.path).json" })
    }

    /// The table in SOURCES.md names every workbook with the SHA-256 it has.
    @Test func sourcesListEveryWorkbookWithItsHash() throws {
        let sources = try String(contentsOf: corpusRoot.appending(path: "SOURCES.md"), encoding: .utf8)
        for book in expected {
            let line = sources.split(separator: "\n").first { $0.hasPrefix("| `\(book.path)` |") }
            let hash = try sha256(corpusRoot.appending(path: book.path))
            #expect(line?.contains("`\(hash)`") == true, "\(book.path)")
        }
    }
}
