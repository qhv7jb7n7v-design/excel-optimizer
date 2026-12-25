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
    // A-04 (0.5): the styles; the analyzer says the names STYLE-002 could merge under that operation's code
    "A-04": ["unusedNamedStyles", "heavyStyles", "duplicateDxfs", "manyDxfs", "styleOverview"],
    "STYLE-002": ["duplicateNamedStyles"],
    // A-05 (0.3): the codes of the range techcards, and its own for a part that cannot be read
    "A-05": ["partUnreadable"],
    // A-06 and A-07 (0.4): names and external links
    "A-06": [
        "unusedNames", "sharedWorkbookHistory", "unreadablePart", "linkListBroken", "tooManyNames", "tooManyLinks",
        "tooManyMentions", "indirect", "vba", "vbaUnreadable", "powerQuery", "activeXBinary",
    ],
    "A-07": ["unusedLinks", "heldByNames", "linkNumberInUnknownPlace"],
    // A-08 (0.5): formulas
    "A-08": [
        "lostLinks", "lostColumns", "brokenReferences", "brokenNames", "brokenPlaces", "savedErrors", "errorConstants",
        "externalFormulas", "noSavedValues", "binaryWorkbook", "limitExceeded", "partUnreadable", "unchecked",
        "uncheckedPlaces",
    ],
    // GSHEET-001 (0.5): what Google Sheets wrote
    "GSHEET-001": [
        "mayNotOpen", "unknownFunctions", "frozenFormulas", "frozenErrors", "textFormats", "unknownSaved", "origin",
    ],
    // A-09 (1.1): why Excel may not open the workbook
    "A-09": OpeningRule.allCases.map(\.rawValue),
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

    /// A profile of the corpus lets no name of a style out, in JSON or in Markdown.
    @Test func theCorpusProfileHidesTheNamesOfStyles() async throws {
        let url = Fixtures.url("A-04/pos_unused_named.xlsx")
        let runner = AnalysisRunner(analyzers: ModuleCatalog.release01, limits: ReadLimits(), log: QuietLog())
        let result = try await runner.run(url)
        let report = AnalysisReport(
            snapshot: result.snapshot, file: result.file, profile: .corpus, corpusKeyID: "00000000",
            xloptVersion: "0.0.0-test")
        let styles = try #require(report.modules.compactMap { $0.report as? StyleReport }.first)
        let names = try #require(styles.namedStyles?.sampleNames.map(\.value))
        #expect(names.count == 2)
        // in a report a person reads the names are the items of a list
        let readable = MarkdownRenderer(language: .en, sections: ReportSections.release01)
            .render(report, redaction: testRedaction(.userJSON))
        #expect(names.allSatisfy { readable.contains("\n- \($0)\n") })
        let redaction = testRedaction(.corpus)
        let markdown = MarkdownRenderer(language: .en, sections: ReportSections.release01)
            .render(report, redaction: redaction)
        let json = String(decoding: try ReportExport.encode(report, redaction: redaction), as: UTF8.self)
        for name in names {
            // the names are short words: a line of the list and a whole string of the JSON
            #expect(!markdown.contains("\n- \(name)\n") && !json.contains("\"\(name)\""), "\(name)")
        }
    }

    /// A-02's "many custom styles" is shown once, by A-04: not in Markdown and its counts, still in JSON.
    @Test func manyCustomStylesAreSaidOnce() async throws {
        #expect(FindingOverlap.isCovered(FindingCode(rawValue: "A-02.manyCustomCellStyles"), byStyleCounts: true))
        #expect(!FindingOverlap.isCovered(FindingCode(rawValue: "A-02.manyCustomCellStyles"), byStyleCounts: false))
        #expect(!FindingOverlap.isCovered(FindingCode(rawValue: "A-02.manyCellFormats"), byStyleCounts: true))
    }

    /// Too many styles are said in words; no counts, no rows.
    @Test(arguments: ReportLanguage.allCases)
    func theSlowNoteAndTheReasonForNoCountsAreWorded(language: ReportLanguage) {
        let localizer = Localizer(language: language)
        func styles(_ total: Int) -> StyleReport {
            var report = StyleReport()
            report.namedStyles = NamedStyleStats(
                total: total, builtin: 1, custom: total - 1, unused: nil, heldByTables: nil, duplicateGroups: 0,
                duplicateExtra: 0, mergeable: nil, sampleNames: [])
            return report
        }
        // half a second of saving, not less
        #expect(StylesDigest(styles(2_999), localizer: localizer) { $0.value }.slowNote == nil)
        let digest = StylesDigest(styles(3_000), localizer: localizer) { $0.value }
        #expect(digest.slowNote?.contains(language == .ru ? "дольше" : "longer") == true && digest.unavailable == nil)
        #expect(digest.named.first { $0.id == "unused" }?.value == "—")

        for reason in [
            StyleUnavailable.noStyleSheet, .unsupportedEncoding, .partTooLarge, .unreadablePart, .binaryWorkbook,
        ] {
            var empty = StyleReport()
            empty.unavailable = reason
            let digest = StylesDigest(empty, localizer: localizer) { $0.value }
            #expect(digest.unavailable?.hasPrefix("md.") == false, "\(reason)")
            #expect(digest.named.isEmpty && digest.lists.isEmpty && digest.slowNote == nil)
        }
    }

    /// The text of every finding of the fixtures takes its arguments: the fallback of `Localizer` is the key.
    @Test(arguments: ["A-01", "A-02", "A-03", "A-04", "A-08", "A-09", "GSHEET-001"])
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

    /// The section of A-09 never says that no reason is known under a report that begins with one of another module.
    @Test(arguments: [
        "A-09/pos_no_content_type.xlsx", "A-09/pos_sheet_part_missing.xlsx", "A-08/pos_lost_in_names.xlsx",
        "A-09/pos_name_empty.xlsx", "A-09/neg_clean.xlsx",
    ])
    func reasonsOfOtherModules(path: String) async throws {
        let report = try await report(of: Fixtures.url(path))
        let hasReason = (report.findings + report.modules.flatMap(\.findings)).contains {
            ProblemCatalog.topic(of: $0) == .opening
        }
        #expect(hasReason == !path.contains("neg"))
        for language in ReportLanguage.allCases {
            let localizer = Localizer(language: language)
            let text = MarkdownRenderer(language: language, sections: ReportSections.release01).render(
                report, redaction: testRedaction(.userJSON))
            let own = path.contains("name_empty")
            #expect(text.contains(localizer.string("md.a09.none")) == !hasReason)
            #expect(text.contains(localizer.string("md.a09.others")) == (hasReason && !own))
            #expect(text.contains(localizer.string("md.a09.found")) == own)
        }
    }

    @Test(
        arguments: [
            ("A-02/pos_sheet_states.xlsx", "modules-sheet-states"),
            ("A-03/pos_exact_duplicates.xlsx", "modules-duplicates"),
            ("A-02/pos_external_links.xlsx", "modules-external-links"),
            ("A-02/pos_xlsb_structure.xlsb", "modules-xlsb"),
            ("A-01/pos_gap_between_entries.xlsx", "modules-weight-map"),
            ("A-04/pos_named_duplicates.xlsx", "modules-styles"),
            ("A-04/pos_dxf_kinds.xlsx", "modules-style-formats"),
            ("GSHEET-001/pos_wont_open.xlsx", "modules-google-wont-open"),
            ("GSHEET-001/pos_wont_open_places.xlsx", "modules-google-places"),
            ("GSHEET-001/pos_frozen.xlsx", "modules-google-frozen"),
            ("GSHEET-001/pos_text_format.xlsx", "modules-google-text"),
            ("A-08/pos_links.xlsx", "modules-formula-links"),
            ("A-08/pos_lost_in_names.xlsx", "modules-formula-names"),
            ("A-08/pos_places.xlsx", "modules-formula-places"),
            ("A-08/pos_saved_errors.xlsx", "modules-formula-errors"),
            ("A-09/pos_name_empty.xlsx", "modules-opening-names"),
            ("A-09/pos_formula_arguments.xlsx", "modules-opening-sheet"),
        ], ReportLanguage.allCases)
    func golden(fixture: (path: String, name: String), language: ReportLanguage) async throws {
        let text = MarkdownRenderer(language: language, sections: ReportSections.release01).render(
            try await report(of: Fixtures.url(fixture.path)), redaction: testRedaction(.userJSON))
        try expectGolden(text, "md/\(fixture.name).\(language.rawValue).md")
    }
}
