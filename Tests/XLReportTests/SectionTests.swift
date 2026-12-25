import Foundation
import Testing

@testable import XLModules
@testable import XLReport

private let hostileName = "a|b*c`d<script>e\nf\u{1B}[31mg\u{202E}h_i[j](k)#"
private let address = "https://example.com/secret-budget"

private func text<Section: ModuleSection>(
    _ section: Section, of report: any AnalyzerReport, _ language: ReportLanguage = .en,
    profile: ExportProfile = .userJSON
) -> String {
    section.lines(for: report, localizer: Localizer(language: language), redaction: testRedaction(profile))
        .joined(separator: "\n")
}

private func structure(externalLinks: [ExternalLinkInfo]) -> WorkbookStructure {
    let sheet = SheetInfo(
        index: 0, sheetId: .value(1), name: .value(SensitiveText(value: hostileName, sensitivity: .userName)),
        kind: .worksheet, state: .value(.hidden), part: PartName(rawValue: "/xl/worksheets/sheet1.xml"),
        codeName: .absent, dimension: .value("A1|<b>\u{1B}"), tables: [], pivotTables: [], slicerCount: .absent,
        timelineCount: .absent, chartCount: 0, comments: nil)
    return WorkbookStructure(
        isPackageLevelOnly: true, workbookCodeName: .absent, sheets: [sheet], sheetOrderKnown: false,
        styles: .unavailable(.binaryPart), definedNames: .unavailable(.binaryPart),
        macros: MacroSummary(vba: nil, macroSheetCount: 0, dialogSheetCount: 0, hasMacros: false),
        pivotCaches: [], externalLinks: externalLinks, slicerCacheCount: 0, timelineCacheCount: 0,
        connectionCount: .absent, sharedStrings: .absent, personCount: .absent)
}

private let link = ExternalLinkInfo(
    part: PartName(rawValue: "/xl/externalLinks/externalLink1.xml"), kind: .value(.externalBook),
    target: .value(SensitiveText(value: address, sensitivity: .address)), listedInWorkbook: .absent)

@Suite struct SectionTests {
    @Test(arguments: [ExportProfile.userJSON, .corpus])
    func namesAreEscapedAndAddressesHashed(profile: ExportProfile) {
        let result = text(StructureSection(), of: structure(externalLinks: [link]), profile: profile)
        #expect(!result.contains("secret-budget"))
        #expect(!result.contains("<script>"))
        #expect(!result.unicodeScalars.contains("\u{1B}"))
        #expect(!result.unicodeScalars.contains("\u{202E}"))
        // a table row stays one line with its own seven cells
        let row = result.split(separator: "\n").filter { $0.contains("| hidden |") }
        #expect(row.count == 1)
        #expect(row.first?.replacing("\\|", with: "").filter { $0 == "|" }.count == 8)
        #expect(result.contains("A1\\|\\<b\\>"))
        if profile == .corpus {
            #expect(!result.contains("script"))
        } else {
            #expect(result.contains("a\\|b\\*c\\`d\\<script\\>e f"))
        }
    }

    @Test func theRendererHashesAddressesOfAnInterfaceExport() throws {
        let snapshot = WorkbookSnapshot(
            format: FormatInfo(verdict: .spreadsheet, kind: .xlsx, conformance: .transitional, isSigned: false),
            policy: FormatPolicy(
                verdict: .spreadsheet, canAnalyze: true, writeScope: .full, writeBlockers: [],
                writeConfirmations: []), preflightFindings: [],
            modules: [
                ModuleResult(
                    module: StructureAnalyzer().id, schemaVersion: 1, status: .completed,
                    report: structure(externalLinks: [link]), findings: [])
            ])
        let report = AnalysisReport(
            snapshot: snapshot,
            file: FileFacts(name: SensitiveText(value: "a.xlsx", sensitivity: .userName), size: 1, sha256: nil),
            profile: .userJSON, corpusKeyID: nil, xloptVersion: "0.0.0-test")
        let result = MarkdownRenderer(language: .en, sections: ReportSections.release01)
            .render(report, redaction: Redaction(profile: .interface, key: nil))
        #expect(!result.contains("secret-budget"))
        #expect(result.contains("Addresses are replaced by hashes."))
    }

    @Test func unavailableIsSaidWithItsReason() {
        let report = structure(externalLinks: [])
        let english = text(StructureSection(), of: report)
        #expect(english.contains("no data (binary .xlsb part)"))
        #expect(english.contains("Package level only"))
        #expect(english.contains("No external links."))
        #expect(text(StructureSection(), of: report, .ru).contains("нет данных (двоичная часть .xlsb)"))
    }

    @Test func externalImagesAreHashed() {
        let image = ExternalImageRef(
            sourcePart: PartName(rawValue: "/xl/drawings/drawing1.xml"), relationshipId: "r<1>",
            target: SensitiveText(value: address, sensitivity: .address), kinds: [.picture])
        let result = text(ImagesSection(), of: ImagesReport(externalImages: [image]))
        #expect(!result.contains("secret-budget"))
        #expect(result.contains("r\\<1\\>"))
        #expect(result.contains("No images."))
    }

    @Test func numbers() {
        let english = ReportWording(Localizer(language: .en))
        let russian = ReportWording(Localizer(language: .ru))
        #expect(english.percent(0.12345) == "12.3%")
        #expect(russian.percent(0.5) == "50\u{A0}%")
        #expect(russian.decimal(Fixed1(rounding: 1234.5)) == "1\u{A0}234,5")
    }

    /// A key without a text comes out as the key itself.
    @Test(arguments: ReportLanguage.allCases)
    func everyNameHasAText(language: ReportLanguage) {
        let wording = ReportWording(Localizer(language: language))
        var names = WeightCategory.allCases.map(wording.category)
        names += [.worksheet, .chartsheet, .dialogsheet, .macrosheet, .intlMacrosheet].map(wording.sheetKind)
        names += [.visible, .hidden, .veryHidden].map(wording.sheetState)
        names += [.externalBook, .dde, .ole].map(wording.linkKind)
        names += UnavailableReason.allCases.map(wording.noData)
        #expect(!names.contains { $0.contains("md.") })
    }

    @Test(
        arguments: ["A-01", "A-02", "A-03", "A-08", "A-09", "GSHEET-001"], ReportLanguage.allCases)
    func everyFixtureGivesSectionsWithoutKeys(set: String, language: ReportLanguage) async throws {
        for url in try Fixtures.files(set) {
            let runner = AnalysisRunner(analyzers: ModuleCatalog.release01, limits: ReadLimits(), log: QuietLog())
            let result = try await runner.run(url)
            for module in result.snapshot.modules {
                guard let report = module.report else { continue }
                let section = try #require(ReportSections.release01.first { $0.module == module.module })
                let lines = section.lines(
                    for: report, localizer: Localizer(language: language), redaction: testRedaction(.userJSON))
                // a workbook without names has no section about them, one without links none about links
                let formulas = report as? FormulaReport
                let hasNothing =
                    (report as? NameReport)?.total == 0 || (report as? LinkReport)?.total == 0
                    || (report as? GoogleSheetsReport).map { $0.sheets.isEmpty && $0.places.isEmpty } == true
                    || (formulas?.formulas == 0 && formulas?.sheets.isEmpty == true && formulas?.places.isEmpty == true)
                #expect(lines.isEmpty == hasNothing, "\(url.lastPathComponent) \(module.module.rawValue)")
                #expect(!lines.contains { $0.contains("md.") }, "\(url.lastPathComponent)")
            }
        }
    }
}
