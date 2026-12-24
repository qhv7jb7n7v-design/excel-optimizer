import Foundation
import Testing

@testable import XLReport

private struct Nothing: AnalyzerReport {
    static let schemaVersion = 1
}

private let hostileName = "a|b*c`d<script>e\nf\u{1B}[31mg\u{202E}h_i[j](k)#"
private let address = "https://example.com/secret-budget"

private func hostileReport() -> AnalysisReport {
    let name = TextArgument.sensitive(SensitiveText(value: hostileName, sensitivity: .userName))
    let link = TextArgument.sensitive(SensitiveText(value: address, sensitivity: .address))
    let part = PartName(rawValue: "/xl/worksheets/<b>`\n# x.xml")
    let findings = [
        Finding(
            code: FindingCode(rawValue: "X-01.hostile"), severity: .warning,
            message: LocalizedText(key: "stub.hostile", arguments: [name, link]),
            subjects: [
                .part(part), .sheet(.tabIndex(0)), .relationship(source: part, id: "r\u{7}1"),
                .imageUsage(source: part, relationshipId: "r2"),
            ]),
        Finding(
            code: FindingCode(rawValue: "X-01.note"), severity: .info, message: LocalizedText(key: "stub.note")),
    ]
    let format = FormatInfo(verdict: .spreadsheet, kind: .xlsm, conformance: .transitional, isSigned: true)
    let policy = FormatPolicy(
        verdict: .spreadsheet, canAnalyze: true, writeScope: .full, writeBlockers: WriteBlocker.allCases,
        writeConfirmations: [.signedPackage])
    let snapshot = WorkbookSnapshot(
        format: format, policy: policy, preflightFindings: [],
        modules: [
            ModuleResult(
                module: ModuleID(rawValue: "X-01"), schemaVersion: 1, status: .completed, report: Nothing(),
                findings: findings),
            ModuleResult(
                module: ModuleID(rawValue: "X-02"), schemaVersion: 1,
                status: .failed(LocalizedText(key: "module.status.failed", arguments: [.literal("Broken")])),
                report: nil, findings: []),
        ])
    let file = FileFacts(
        name: SensitiveText(value: hostileName + ".xlsm", sensitivity: .userName), size: 12_345_678, sha256: nil)
    return AnalysisReport(
        snapshot: snapshot, file: file, profile: .userJSON, corpusKeyID: nil, xloptVersion: "0.0.0-test")
}

private func report(of path: String) async throws -> AnalysisReport {
    let runner = AnalysisRunner(analyzers: [], limits: ReadLimits(), log: QuietLog())
    let result = try await runner.run(Fixtures.url(path))
    return AnalysisReport(
        snapshot: result.snapshot, file: result.file, profile: .userJSON, corpusKeyID: nil,
        xloptVersion: "0.0.0-test")
}

@Suite struct MarkdownTests {
    @Test(
        arguments: [
            ("F-01/pos_xlsm_as_xlsx_ext.xlsx", "extension-mismatch"),
            ("A-01/pos_trailing_bytes.xlsx", "trailing-bytes"),
            ("F-01/neg_random.xlsx", "rejected"),
        ], ReportLanguage.allCases)
    func golden(fixture: (path: String, name: String), language: ReportLanguage) async throws {
        let text = MarkdownRenderer(language: language).render(
            try await report(of: fixture.path), redaction: testRedaction(.userJSON))
        try expectGolden(text, "md/\(fixture.name).\(language.rawValue).md")
    }

    @Test(arguments: ReportLanguage.allCases)
    func stubGolden(language: ReportLanguage) throws {
        let text = MarkdownRenderer(language: language).render(hostileReport(), redaction: testRedaction(.userJSON))
        try expectGolden(text, "md/stub.\(language.rawValue).md")
    }

    @Test(arguments: [ExportProfile.userJSON, .interface])
    func nothingFromTheFileIsMarkup(profile: ExportProfile) {
        let text = MarkdownRenderer(language: .en).render(hostileReport(), redaction: testRedaction(profile))
        #expect(!text.contains("<script>"))
        #expect(text.contains("\\<script\\>"))
        #expect(!text.contains("secret-budget"))
        #expect(!text.unicodeScalars.contains("\u{1B}"))
        #expect(!text.unicodeScalars.contains("\u{202E}"))
        #expect(!text.unicodeScalars.contains("\u{7}"))
        // no line of the report starts inside a value
        #expect(!text.split(separator: "\n").contains { $0.hasPrefix("f") || $0.hasPrefix("# x") })
    }

    @Test func aSectionOfAModuleIsUsed() {
        struct Section: ModuleSection {
            let module = ModuleID(rawValue: "X-01")
            func lines(for report: any AnalyzerReport, localizer: Localizer, redaction: Redaction) -> [String] {
                report is Nothing ? ["section of X-01"] : []
            }
        }
        let text = MarkdownRenderer(language: .en, sections: [Section()])
            .render(hostileReport(), redaction: testRedaction(.userJSON))
        #expect(text.contains("\nsection of X-01\n"))
    }

    @Test func controlCharacters() {
        #expect(TextSafety.sanitized("a\tb\nc\u{0}d\u{7F}e\u{9B}f\r") == "a\tb\nc\u{FFFD}d\u{FFFD}e\u{FFFD}f\u{FFFD}")
        #expect(TextSafety.line("a\tb\nc\u{2028}d") == "a b c d")
        #expect(TextSafety.sanitized("a\u{200E}b\u{200F}c\u{61C}d") == "a\u{FFFD}b\u{FFFD}c\u{FFFD}d")
    }

    @Test func anAddressIsNoLinkByItself() {
        #expect(TextSafety.markdown("https://a.example/b") == #"https\://a.example/b"#)
        #expect(TextSafety.markdown("see www.a.example, WWW.b") == #"see www\.a.example, WWW\.b"#)
        #expect(TextSafety.markdown("a: b/c, ww.x, 1:2, x:/y") == "a: b/c, ww.x, 1:2, x:/y")
        #expect(TextSafety.markdown("://") == #"\://"#)
        #expect(TextSafety.markdown("end:") == "end:")
    }
}
