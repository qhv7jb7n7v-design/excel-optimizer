import Foundation
import Testing
import XLModules
import XLReport

/// Every finding code the analyzers can give (techcards A-01…A-03, §14; RANGE-001…003).
private let moduleCodes: [String: [String]] = [
    "A-01": ["orphanPart", "noContentType", "brokenRelationship", "overrideWithoutPart", "sheetNamesUnavailable"],
    "A-02": [
        "noVisibleSheet", "sheetPartMissing", "sheetRelationshipUnexpected", "sheetRelationshipUnlisted",
        "duplicateSheetName", "hiddenSheets", "veryHiddenSheets", "largeDimension", "styleCountMismatch",
        "manyCellFormats", "manyDxfs", "manyCustomCellStyles", "definedNamesWithRefError", "hiddenDefinedNames",
        "duplicateDefinedName", "localSheetIdOutOfRange", "pivotCacheWithoutPivotTable", "externalLinksPresent",
        "externalReferenceMismatch", "vbaProjectNotCfb", "vbaInNonMacroWorkbook", "vbaPresentAffectsNames",
        "macroSheetsPresent", "dialogSheetsPresent", "partUnreadable", "mixedConformance",
    ],
    "A-03": [
        "exactDuplicates", "sameBytesAsOrphan", "formatMismatch", "oversizedResolution", "uncompressedBitmap",
        "hugePixelCount", "imageTooLarge", "unreadableImageHeader", "unparsedSource", "externalImage",
        "brokenImageReference", "unreferencedImageRelationship", "partUnreadable",
    ],
    // A-05 (0.3): the codes of the range techcards, and its own for a part that cannot be read
    "A-05": ["partUnreadable"],
    "RANGE-001": [
        "tail", "tailNoData", "formatDependentFormulas", "binaryWorkbook", "unreadableSheet", "unsupportedEncoding",
        "limitExceeded",
    ],
    "RANGE-002": ["rowColumnStyles"],
    "RANGE-003": ["duplicateRules", "brokenReferences", "unexpectedMarkup"],
]

private let allCodes = Set(moduleCodes.flatMap { module, names in names.map { "\(module).\($0)" } })

private func report(of url: URL) async throws -> AnalysisReport {
    let runner = AnalysisRunner(analyzers: ModuleCatalog.release01, limits: ReadLimits(), log: QuietLog())
    let result = try await runner.run(url)
    return AnalysisReport(
        snapshot: result.snapshot, file: result.file, profile: .userJSON, corpusKeyID: nil,
        xloptVersion: "0.0.0-test")
}

@Suite struct ModuleReportTests {
    @Test(arguments: ReportLanguage.allCases)
    func everyCodeHasAText(language: ReportLanguage) {
        let localizer = Localizer(language: language)
        for (module, names) in moduleCodes {
            for name in names {
                #expect(localizer.hasText(for: "finding.\(module).\(name)"), "\(language) \(module).\(name)")
            }
        }
    }

    /// The text of every finding of the fixtures takes its arguments: the fallback of `Localizer` is the key.
    @Test(arguments: ["A-01", "A-02", "A-03"])
    func findingsOfTheFixturesAreWorded(set: String) async throws {
        for url in try Fixtures.files(set) {
            let report = try await report(of: url)
            for language in ReportLanguage.allCases {
                let localizer = Localizer(language: language)
                for finding in report.modules.flatMap(\.findings) {
                    let text = localizer.text(finding.message, redaction: testRedaction(.userJSON))
                    #expect(!text.hasPrefix("finding."), "\(url.lastPathComponent): \(text)")
                    #expect(allCodes.contains(finding.code.rawValue), "\(finding.code.rawValue) is not in the list")
                }
            }
        }
    }

    @Test(
        arguments: [
            ("A-02/pos_sheet_states.xlsx", "modules-sheet-states"),
            ("A-03/pos_exact_duplicates.xlsx", "modules-duplicates"),
            ("A-02/pos_external_links.xlsx", "modules-external-links"),
            ("A-02/pos_xlsb_structure.xlsb", "modules-xlsb"),
            ("A-01/pos_gap_between_entries.xlsx", "modules-weight-map"),
        ], ReportLanguage.allCases)
    func golden(fixture: (path: String, name: String), language: ReportLanguage) async throws {
        let text = MarkdownRenderer(language: language, sections: ReportSections.release01).render(
            try await report(of: Fixtures.url(fixture.path)), redaction: testRedaction(.userJSON))
        try expectGolden(text, "md/\(fixture.name).\(language.rawValue).md")
    }
}
