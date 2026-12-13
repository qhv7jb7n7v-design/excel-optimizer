import Crypto
import Foundation
import Testing

@testable import XLCore

private func sampleSnapshot() -> WorkbookSnapshot {
    let format = FormatInfo(verdict: .spreadsheet, kind: .xlsx)
    return WorkbookSnapshot(
        format: format, policy: FormatPolicy(verdict: .spreadsheet, canAnalyze: true, writeScope: .full),
        preflightFindings: sampleFindings(),
        modules: [
            ModuleResult(
                module: ModuleID(rawValue: "A-02"), schemaVersion: 1, status: .completed,
                report: SampleReport.standard, findings: sampleFindings()),
            ModuleResult(
                module: ModuleID(rawValue: "A-01"), schemaVersion: 2,
                status: .failed(LocalizedText(key: "module.status.failed", arguments: [.literal("Broken")])),
                report: nil, findings: []),
        ])
}

private func encoded(_ profile: ExportProfile, fileName: String = "Отчёт Петрова.xlsx") throws -> String {
    let facts = FileFacts(
        name: SensitiveText(value: fileName, sensitivity: .userName), size: 10,
        sha256: String(repeating: "a", count: 64))
    let report = AnalysisReport(
        snapshot: sampleSnapshot(), file: facts, profile: profile, corpusKeyID: "0011aabb", xloptVersion: "0.0.0-test")
    let data = try ReportExport.encode(report, redaction: testRedaction(profile))
    return try #require(String(data: data, encoding: .utf8))
}

private func object(_ text: String) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
}

@Suite struct ReportTests {
    @Test func theSameReportGivesTheSameBytes() throws {
        let first = try encoded(.userJSON)
        #expect(try encoded(.userJSON) == first)
        #expect(first.hasSuffix("}\n"))
    }

    @Test func theCorpusProfileShowsNoNames() throws {
        let text = try encoded(.corpus)
        #expect(!text.contains("Иванова"))
        #expect(!text.contains("Петрова"))
        #expect(!text.contains("Secret"))
        #expect(text.contains("\"keyID\" : \"0011aabb\""))
    }

    @Test func theUserProfileHidesAddressesOnly() throws {
        let text = try encoded(.userJSON)
        #expect(text.contains(SampleReport.sheet))
        #expect(text.contains("Отчёт Петрова.xlsx"))
        #expect(!text.contains("Secret"))
        #expect(text.contains("\"keyID\" : null"))
    }

    @Test func theInterfaceProfileKeepsEverything() throws {
        let text = try encoded(.interface)
        #expect(text.contains(SampleReport.sheet))
        #expect(text.contains("Secret"))
    }

    @Test func aRedactionOfAnotherProfileIsRefused() throws {
        let report = AnalysisReport(
            snapshot: sampleSnapshot(),
            file: FileFacts(name: SensitiveText(value: "a", sensitivity: .userName), size: nil, sha256: nil),
            profile: .corpus, corpusKeyID: nil, xloptVersion: "0")
        #expect(throws: EncodingError.self) {
            try ReportExport.encode(report, redaction: testRedaction(.userJSON))
        }
    }

    @Test func hashesDependOnTheKey() throws {
        let link = SampleReport.standard.link
        let first = try Redaction.random(profile: .userJSON).exported(link)
        #expect(first != (try Redaction.random(profile: .userJSON).exported(link)))
        #expect(first.count == 16)
        #expect(try testRedaction(.corpus).exported(link) == (try testRedaction(.corpus).exported(link)))
        #expect(throws: RedactionError.self) { try Redaction(profile: .corpus, key: nil).exported(link) }
    }

    @Test func rootAndModuleEntries() throws {
        let root = try object(try encoded(.userJSON))
        #expect(
            Set(root.keys) == [
                "reportFormatVersion", "xloptVersion", "file", "export", "summary", "format", "policy", "findings",
                "modules",
            ])
        let summary = try #require(root["summary"] as? [String: Any])
        #expect(summary["verdict"] as? String == "supported")
        #expect(summary["findings"] as? [String: Int] == ["info": 2, "warning": 2, "error": 0])
        #expect(summary["modules"] as? [String: Int] == ["completed": 1, "failed": 1, "skipped": 0])

        let modules = try #require(root["modules"] as? [[String: Any]])
        #expect(modules.map { $0["module"] as? String } == ["A-01", "A-02"])
        #expect(modules[0]["status"] as? String == "failed")
        #expect(modules[0]["report"] is NSNull)
        #expect(modules[1]["status"] as? String == "completed")
        #expect(modules[1]["statusMessage"] is NSNull)
        let report = try #require(modules[1]["report"] as? [String: Any])
        let row = try #require((report["rows"] as? [[String: Any]])?.first)
        #expect(row["present"] as? Int == 12)
        #expect(row["missing"] is NSNull)
        #expect(row["unreadable"] as? [String: String] == ["unavailable": "binaryPart"])
        #expect(try encoded(.userJSON).contains("\"share\" : 33.4"))
    }

    @Test func findingsComeInReportOrder() {
        func finding(_ code: String, _ severity: Severity, _ key: String, _ part: String? = nil) -> Finding {
            Finding(
                code: FindingCode(rawValue: code), severity: severity, message: LocalizedText(key: key),
                subjects: part.map { [.part(PartName(rawValue: $0))] } ?? [])
        }
        let ordered = [
            finding("A.a", .warning, "z"), finding("A.b", .info, "a"), finding("A.b", .warning, "a"),
            finding("A.b", .warning, "b"), finding("A.b", .info, "a", "/1"), finding("A.b", .info, "a", "/2"),
        ]
        #expect(ordered.reversed().map { $0 }.inReportOrder == ordered)
        #expect(ordered.inReportOrder == ordered)
    }

    @Test(arguments: try Fixtures.files("F-01"))
    func theSummaryVerdictIsThatOfTheTechCard(url: URL) async throws {
        struct Row: Decodable { let verdict: String }
        let data = try Data(contentsOf: Fixtures.url("F-01/expected.json"))
        let rows = try JSONDecoder().decode([String: Row].self, from: data)
        let expected = try #require(rows[url.lastPathComponent]).verdict
        let names: [String: DisplayVerdict] = [
            "supported": .supported, "package_only": .packageOnly, "analysis_only": .analysisOnly,
            "extension_mismatch": .analysisOnly, "encrypted": .encrypted, "legacy_xls": .legacyXls,
            "not_spreadsheet": .notSpreadsheet, "corrupted": .corrupted, "unsupported": .unsupported,
        ]
        let result = await preflight(url, limits: ReadLimits(), log: QuietLog())
        let snapshot = WorkbookSnapshot(
            format: result.format, policy: result.policy, preflightFindings: result.findings, modules: [])
        #expect(ReportSummary(snapshot).verdict == names[expected])
    }

    @Test func factsOfTheFile() throws {
        let url = Fixtures.url("F-01/pos_xlsx_minimal.xlsx")
        let data = try Data(contentsOf: url)
        let facts = try FileFacts.read(try ReadOnlyFile(url: url), url: url)
        #expect(facts.name.value == "pos_xlsx_minimal.xlsx")
        #expect(facts.size == Int64(data.count))
        #expect(facts.sha256 == SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        let missing = try FileFacts.read(nil, url: url)
        #expect(missing.size == nil && missing.sha256 == nil)
    }
}
