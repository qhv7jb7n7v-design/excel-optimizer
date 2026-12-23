import Foundation
import Testing
import XLReport

@testable import XLModules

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
    // A-06 and A-07 (0.4): names and external links
    "A-06": [
        "unusedNames", "sharedWorkbookHistory", "unreadablePart", "linkListBroken", "tooManyNames", "tooManyLinks",
        "tooManyMentions", "indirect", "vba", "vbaUnreadable", "powerQuery", "activeXBinary",
    ],
    "A-07": ["unusedLinks", "heldByNames", "linkNumberInUnknownPlace"],
    "RANGE-001": [
        "tail", "tailNoData", "noDataCleared", "formatDependentFormulas", "binaryWorkbook", "unreadableSheet",
        "unsupportedEncoding", "limitExceeded", "keptVisible", "keptProtected",
    ],
    "RANGE-002": ["rowColumnStyles", "keptVisible", "keptProtected"],
    "RANGE-003": ["duplicateRules", "brokenReferences", "unexpectedMarkup", "unreadableSheet", "limitExceeded"],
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

    /// RANGE-001 puts the reason cells stay into the finding as a code; the text says it in words.
    @Test(arguments: ReportLanguage.allCases)
    func everyReasonOfTheKeptCellsIsWorded(language: ReportLanguage) {
        let localizer = Localizer(language: language)
        let visible: Set<KeptReason> = [.fill, .border, .alignment, .protection, .unknownStyle]
        let texts = KeptReason.allCases.map { reason in
            localizer.text(
                LocalizedText(
                    key: "finding.RANGE-001.\(visible.contains(reason) ? "keptVisible" : "keptProtected")",
                    arguments: [.literal(reason.rawValue), .integer(4_321), .integer(7)]),
                redaction: testRedaction(.userJSON))
        }
        for (reason, text) in zip(KeptReason.allCases, texts) {
            let words = localizer.string("md.kept.\(reason.rawValue)")
            #expect(localizer.hasText(for: "md.kept.\(reason.rawValue)"), "\(language) \(reason.rawValue)")
            #expect(text.contains(words) && !text.hasPrefix("finding."), "\(text)")
            #expect(text.contains("7") && !text.contains("%"), "\(text)")
        }
        #expect(Set(texts).count == KeptReason.allCases.count)
    }

    /// RANGE-002 says the same of rows and ranges of columns, and has two reasons of its own.
    @Test(arguments: ReportLanguage.allCases)
    func everyReasonOfTheKeptLinesIsWorded(language: ReportLanguage) {
        let localizer = Localizer(language: language)
        let visible: Set<KeptReason> = [.fill, .border, .alignment, .protection, .unknownStyle]
        let reasons =
            KeptReason.allCases.map { (code: $0.rawValue, isVisible: visible.contains($0)) }
            + [LineStyleOptimizer.validation, LineStyleOptimizer.crossesData].map { (code: $0, isVisible: false) }
        let texts = reasons.map { reason in
            localizer.text(
                LocalizedText(
                    key: "finding.RANGE-002.\(reason.isVisible ? "keptVisible" : "keptProtected")",
                    arguments: [.literal(reason.code), .integer(5), .integer(6), .integer(8)]),
                redaction: testRedaction(.userJSON))
        }
        for (reason, text) in zip(reasons, texts) {
            let words = localizer.string("md.kept.\(reason.code)")
            #expect(localizer.hasText(for: "md.kept.\(reason.code)"), "\(language) \(reason.code)")
            #expect(text.contains(words) && !text.hasPrefix("finding."), "\(text)")
            #expect(["5", "6", "8"].allSatisfy(text.contains) && !text.contains("%"), "\(text)")
        }
        #expect(Set(texts).count == reasons.count)
    }

    /// RANGE-003 puts the reason into the finding as a code; the text says it in words.
    @Test(arguments: ReportLanguage.allCases)
    func bothReasonsOfTheRuleLimitAreWorded(language: ReportLanguage) {
        let localizer = Localizer(language: language)
        let sheet = TextArgument.sensitive(SensitiveText(value: "Data", sensitivity: .userName))
        let texts = RuleMergeOptimizer.LimitReason.allCases.map { reason in
            localizer.text(
                LocalizedText(
                    key: "finding.RANGE-003.limitExceeded", arguments: [sheet, .literal(reason.rawValue)]),
                redaction: testRedaction(.userJSON))
        }
        for (reason, text) in zip(RuleMergeOptimizer.LimitReason.allCases, texts) {
            #expect(text.contains("Data"), "\(text)")
            #expect(!text.contains(reason.rawValue) && !text.hasPrefix("finding."), "\(text)")
        }
        #expect(Set(texts).count == RuleMergeOptimizer.LimitReason.allCases.count)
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
