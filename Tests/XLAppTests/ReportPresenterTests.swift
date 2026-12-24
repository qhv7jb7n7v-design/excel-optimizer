import Foundation
import Observation
import Synchronization
import Testing
import XLCore
import XLModules
import XLReport

@testable import XLApp

/// Every string of a value, at any depth. The ids are not shown: some of them are catalog keys.
private func strings(of value: Any) -> [String] {
    if let string = value as? String { return [string] }
    return Mirror(reflecting: value).children.flatMap { child in
        child.label == "id" ? [] : strings(of: child.value)
    }
}

private let keyPrefixes = ["ui.", "md.", "finding.", "module."]

private func expectWords(_ screen: ReportScreen, sourceLocation: SourceLocation = #_sourceLocation) {
    let raw = strings(of: screen).filter { text in
        keyPrefixes.contains { text.hasPrefix($0) } || text.contains("<hidden>")
    }
    #expect(raw == [], sourceLocation: sourceLocation)
}

private let verdicts: [DisplayVerdict] = [
    .supported, .packageOnly, .analysisOnly, .encrypted, .legacyXls, .notSpreadsheet, .corrupted, .unsupported,
]

private func policy(_ verdict: DisplayVerdict) -> FormatPolicy {
    let container: ContainerVerdict =
        switch verdict {
        case .supported, .packageOnly, .analysisOnly: .spreadsheet
        case .encrypted: .encrypted
        case .legacyXls: .legacyXls
        case .notSpreadsheet: .notSpreadsheet
        case .corrupted: .corrupted
        case .unsupported: .unsupported
        }
    let refused = container != .spreadsheet
    return FormatPolicy(
        verdict: container, canAnalyze: !refused,
        writeScope: refused ? .none : verdict == .packageOnly ? .packageOnly : .full,
        writeBlockers: verdict == .analysisOnly ? [.addIn] : [])
}

private func result(
    _ policy: FormatPolicy, modules: [ModuleResult] = [], findings: [Finding] = []
) -> AnalysisResult {
    AnalysisResult(
        snapshot: WorkbookSnapshot(
            format: FormatInfo(verdict: .corrupted), policy: policy, preflightFindings: findings, modules: modules),
        file: FileFacts(name: SensitiveText(value: "book.xlsx", sensitivity: .userName), size: nil, sha256: nil))
}

private func analyzed(_ path: String, _ language: ReportLanguage) async throws -> ReportScreen {
    let result = try await RunnerService().run(AnalysisFixtures.url(path)) { _ in }
    return ReportPresenter(language: language).screen(result)
}

@Suite struct ReportPresenterTests {
    @Test(arguments: verdicts, ReportLanguage.allCases)
    func everyVerdictReadsAsWords(verdict: DisplayVerdict, language: ReportLanguage) {
        let screen = ReportPresenter(language: language).screen(result(policy(verdict)))
        let refused = ![.supported, .packageOnly, .analysisOnly].contains(verdict)

        #expect(screen.verdict.verdict == verdict)
        #expect(!screen.verdict.title.isEmpty)
        #expect(!screen.verdict.symbol.isEmpty)
        #expect(screen.verdict.isRefusal == refused)
        #expect((screen.verdict.advice != nil) == refused)
        #expect(screen.sections == (refused ? [] : [.overview, .findings]))
        #expect((screen.verdict.tone == .good) == (verdict == .supported))
        expectWords(screen)
    }

    @Test(arguments: ReportLanguage.allCases)
    func verdictsHaveTitlesOfTheirOwn(language: ReportLanguage) {
        let localizer = Localizer(language: language)
        let titles = verdicts.map { VerdictPresentation(policy: policy($0), localizer: localizer).title }

        #expect(Set(titles).count == verdicts.count)
    }

    @Test(arguments: ReportLanguage.allCases)
    func everyWriteBlockerAndConfirmationReadsAsWords(language: ReportLanguage) {
        let all = FormatPolicy(
            verdict: .spreadsheet, canAnalyze: true, writeScope: .full, writeBlockers: WriteBlocker.allCases,
            writeConfirmations: WriteConfirmation.allCases)

        let screen = ReportPresenter(language: language).screen(result(all))

        #expect(screen.verdict.verdict == .analysisOnly)
        #expect(Set(screen.verdict.blockers).count == WriteBlocker.allCases.count)
        #expect(screen.verdict.blockersTitle != nil)
        #expect(Set(screen.verdict.confirmations).count == WriteConfirmation.allCases.count)
        #expect(screen.file.signedNote != nil)
        expectWords(screen)
    }

    @Test(arguments: ReportLanguage.allCases)
    func aFailedAndASkippedModuleShowTheirStatusAndFindings(language: ReportLanguage) throws {
        let failure = LocalizedText(
            key: "finding.moduleFailed", arguments: [.literal("A-02"), .literal("Failure")])
        let finding = Finding(
            code: FindingCode(rawValue: "A-02.moduleFailed"), severity: .error, message: failure)
        let modules = [
            ModuleResult(
                module: ModuleID(rawValue: "A-01"), schemaVersion: 1,
                status: .skipped(LocalizedText(key: "module.status.skipped")), report: nil, findings: []),
            ModuleResult(
                module: ModuleID(rawValue: "A-02"), schemaVersion: 1, status: .failed(failure), report: nil,
                findings: [finding]),
        ]

        let screen = ReportPresenter(language: language).screen(result(policy(.supported), modules: modules))

        #expect(screen.sections == [.overview, .findings, .weightMap, .structure])
        let skipped = try #require(screen.weightMap)
        guard case .skipped(let why) = skipped.outcome else {
            Issue.record("not skipped")
            return
        }
        #expect(!why.isEmpty)
        #expect(skipped.content == nil)
        let failed = try #require(screen.structure)
        guard case .failed(let words) = failed.outcome else {
            Issue.record("not failed")
            return
        }
        // the name of the module, neither its code nor the name of the error type
        #expect(words.contains(Localizer(language: language).string("ui.section.structure")))
        #expect(!words.contains("A-02") && !words.contains("Failure"))
        #expect(failed.content == nil)
        #expect(failed.findings.map(\.code) == ["A-02.moduleFailed"])
        #expect(screen.errorCount == 1)
        #expect(screen.findingGroups.map(\.severity) == [.error])
        #expect(screen.heaviest == [])
        expectWords(screen)
    }

    @Test(arguments: ReportLanguage.allCases)
    func findingsAreGroupedTheWorstFirstAndTextFromTheFileStaysOnOneLine(language: ReportLanguage) {
        let name = SensitiveText(value: "Total\n\u{202E}x", sensitivity: .userName)
        let findings = [
            Finding(
                code: FindingCode(rawValue: "A-02.hiddenSheets"), severity: .info,
                message: LocalizedText(key: "finding.A-02.hiddenSheets", arguments: [.integer(1)]),
                subjects: [.sheet(.tabIndex(0))]),
            Finding(
                code: FindingCode(rawValue: "A-02.largeDimension"), severity: .warning,
                message: LocalizedText(key: "finding.A-02.largeDimension", arguments: [.sensitive(name)])),
        ]

        let screen = ReportPresenter(language: language).screen(result(policy(.corrupted), findings: findings))

        #expect(screen.findingGroups.map(\.severity) == [.warning, .info])
        let warning = screen.findingGroups.first?.rows.first
        #expect(warning?.message.contains("Total \u{FFFD}x") == true)
        #expect(screen.findingGroups.last?.rows.first?.objects.count == 1)
        #expect((screen.warningCount, screen.noteCount) == (1, 1))
        expectWords(screen)
    }

    @Test(arguments: [
        ("F-01/pos_xlsx_minimal.xlsx", DisplayVerdict.supported),
        ("F-01/pos_xlsb_skeleton.xlsb", .packageOnly),
        ("F-01/pos_xlam_addin.xlam", .analysisOnly),
        ("F-01/pos_xlsx_backslash_names.xlsx", .analysisOnly),
        ("F-01/neg_lo_encrypted.xlsx", .encrypted),
        ("F-01/neg_lo_xls_biff8.xls", .legacyXls),
        ("F-01/neg_random.xlsx", .notSpreadsheet),
        ("F-01/neg_truncated_zip.xlsx", .corrupted),
        ("F-01/neg_bzip2_method.xlsx", .unsupported),
    ])
    func filesOfEveryVerdictReadAsWords(path: String, verdict: DisplayVerdict) async throws {
        for language in ReportLanguage.allCases {
            let screen = try await analyzed(path, language)

            #expect(screen.verdict.verdict == verdict)
            expectWords(screen)
        }
    }

    @Test(arguments: ["A-01", "A-02", "A-03"])
    func everyFixtureOfTheModulesReadsAsWords(folder: String) async throws {
        let directory = AnalysisFixtures.url(folder)
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { !$0.hasSuffix(".json") }
        #expect(!files.isEmpty)
        for file in files {
            for language in ReportLanguage.allCases {
                expectWords(try await analyzed("\(folder)/\(file)", language))
            }
        }
    }

    @Test func theWeightMapKeepsRawNumbersForSortingBesideTheWords() async throws {
        let screen = try await analyzed("A-02/pos_charts.xlsx", .ru)

        #expect(screen.sections == [.overview, .findings, .weightMap, .structure, .images, .styles])
        let map = try #require(screen.weightMap?.content)
        #expect(map.categories.map(\.footprint) == map.categories.map(\.footprint).sorted(by: >))
        #expect(map.parts.map(\.footprint) == map.parts.map(\.footprint).sorted(by: >))
        #expect(screen.heaviest == Array(map.categories.prefix(3)))
        #expect(map.categories.first?.shareText.hasSuffix("%") == true)
        #expect(map.sheets.isEmpty == false)
    }

    @Test func theStructureShowsTheSheetsAndTheCounts() async throws {
        let screen = try await analyzed("A-02/pos_styles_counts.xlsx", .en)

        let structure = try #require(screen.structure?.content)
        #expect(structure.sheets.first?.position == 1)
        #expect(!structure.sheets.isEmpty)
        #expect(structure.names.count == 6)
        #expect(structure.styles.count == 10)
    }

    @Test(arguments: ReportLanguage.allCases)
    func theStylesShowTheCountsAndTheNames(language: ReportLanguage) async throws {
        let ru = language == .ru
        let screen = try await analyzed("A-04/pos_named_duplicates.xlsx", language)

        #expect(screen.sections.last == .styles)
        let module = try #require(screen.styles)
        #expect(module.title == (ru ? "Стили" : "Styles"))
        #expect(module.findings.allSatisfy { !$0.message.hasPrefix("finding.") && !$0.module.isEmpty })
        let styles = try #require(module.content)
        #expect(styles.unavailable == nil && styles.slowNote == nil)
        #expect(styles.named.map(\.id).first == "total")
        #expect(styles.named.first { $0.id == "duplicateExtra" }?.value == "2")
        #expect(styles.lists.map(\.id).contains("cellFormats"))
        let words = styles.named.map(\.label) + styles.lists.map(\.name) + styles.weights.map(\.label)
        #expect(words.allSatisfy { !$0.hasPrefix("md.") }, "\(words)")
        #expect(styles.weightLine?.hasPrefix(ru ? "В файле:" : "In the file:") == true)
        // on the screen the names are as they are
        let unused = try await analyzed("A-04/pos_unused_named.xlsx", language)
        let content = try #require(unused.styles?.content)
        #expect(content.examples.count == 2)
        #expect(content.examples.allSatisfy { !$0.contains("<hidden>") && !$0.isEmpty })
    }

    @Test func theImagesShowTheDuplicates() async throws {
        let screen = try await analyzed("A-03/pos_exact_duplicates.xlsx", .en)

        let images = try #require(screen.images?.content)
        #expect(!images.images.isEmpty)
        #expect(images.images.allSatisfy { !$0.pixels.isEmpty && !$0.format.isEmpty })
        #expect(images.duplicates.first?.parts.count ?? 0 >= 2)
        #expect(images.facts.count == 3)
    }
}

/// The core keeps codes in the arguments of findings (the JSON report has them); the screen and the Markdown
/// report never show them.
@Suite struct ReportArgumentWordingTests {
    @Test(
        arguments: [
            ("finding.F-01.formatRejected", ["notSpreadsheet", "signature.unknown"]),
            ("finding.F-01.formatRejected", ["unsupported", "io.io"]),
            ("finding.F-01.extensionMismatch", ["xlsm"]),
            ("finding.A-02.partUnreadable", ["p", "binaryPart"]),
            ("finding.A-02.styleCountMismatch", ["cellXfs, numFmts, cellStyles, tableStyles"]),
            ("finding.A-03.formatMismatch", ["p", "jpegXR", "jpeg"]),
            ("finding.moduleFailed", ["A-03", "DecodingError"]),
        ], ReportLanguage.allCases)
    func noCodeReachesTheText(finding: (key: String, codes: [String]), language: ReportLanguage) {
        let words = Localizer(language: language).string(finding.key, finding.codes.map { .literal($0) })

        for code in [
            "notSpreadsheet", "signature.", "io.io", "xlsm,", "binaryPart", "cellXfs", "numFmts", "cellStyles",
            "tableStyles", "jpegXR", "jpeg", "A-03", "DecodingError", "finding.", "md.",
        ] {
            #expect(!words.contains(code))
        }
    }

    @Test(arguments: ReportLanguage.allCases)
    func theTypeOfTheFileReadsAsWords(language: ReportLanguage) throws {
        let wording = ReportWording(Localizer(language: language))
        for kind in [SpreadsheetKind.xlsx, .xlsm, .xltx, .xltm, .xlam, .xlsb] {
            for conformance in [Conformance.transitional, .strict] {
                let line = try #require(
                    wording.fileType(FormatInfo(verdict: .spreadsheet, kind: kind, conformance: conformance)))

                #expect(line.contains("(.\(kind.rawValue))"))
                #expect(!line.contains("md.") && !line.contains("transitional"))
            }
        }
    }
}

@Suite struct ReportSheetVisibilityTests {
    @Test(arguments: ReportLanguage.allCases)
    func hiddenSheetsSayTheyAreHidden(language: ReportLanguage) async throws {
        let screen = try await analyzed("A-02/pos_sheet_states.xlsx", language)

        let wording = ReportWording(Localizer(language: language))
        let visibility = try #require(screen.structure?.content).sheets.map(\.visibility)
        #expect(visibility.contains(wording.sheetState(.hidden)))
        #expect(visibility.contains(wording.sheetState(.veryHidden)))
    }
}

/// Card 1.0-01: the optimization is one click from the overview.
@MainActor @Suite struct ReportOverviewActionTests {
    @Test func theOptimizationComesRightAfterTheOverview() async throws {
        let screen = try await analyzed("A-01/pos_openpyxl_rich.xlsx", .en)

        #expect(screen.sections(withOptimization: false) == screen.sections)
        #expect(
            screen.sections(withOptimization: true)
                == [.overview, .optimize] + Array(screen.sections.dropFirst()))
    }

    @Test(arguments: [("GSHEET-001/pos_wont_open.xlsx", true), ("GSHEET-001/pos_rule.xlsx", false)])
    func theBannerIsThereOnlyForABookThatMayNotOpen(fixture: String, expected: Bool) async throws {
        let screen = try await analyzed(fixture, .en)

        #expect(screen.mayNotOpen == expected)
    }

    @Test(arguments: ReportLanguage.allCases)
    func theButtonAndTheGainFollowThePlan(language: ReportLanguage) async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let (session, found) = await openedSession(try folder.copy("PKG-003/pos_calcchain.xlsx"))
        let model = try #require(found)
        await model.settle()
        let context = OptimizeContext(model: model, source: PlanSource(name: "pos_calcchain.xlsx", size: 40_000))
        let localizer = Localizer(language: language)
        let saved = try #require(model.planScreen(source: context.source, language: language)?.total?.savedBytes)

        #expect(OverviewOptimizeAction.isOffered(model))
        #expect(
            OverviewOptimizeAction.gain(context, localizer: localizer)
                == localizer.t(.overviewOptimizeGain, [.literal(localizer.byteCount(saved))]))

        // the view reads the model in its body: a change of the selection is observed
        let changed = Mutex(false)
        withObservationTracking {
            _ = OverviewOptimizeAction.gain(context, localizer: localizer)
        } onChange: {
            changed.withLock { $0 = true }
        }
        for id in model.selection { model.toggle(id) }
        await model.settle()

        #expect(changed.withLock { $0 })
        #expect(OverviewOptimizeAction.gain(context, localizer: localizer) == nil)
        _ = session
    }

    @Test(arguments: [
        (10_000, 1_000_000, true), (9_999, 1_000_000, false), (1, 100, true), (1, 101, false), (0, 0, false),
        (-5, 100, false),
    ])
    func theGainIsSaidFromOnePercentOfTheFile(saved: Int64, size: Int64, expected: Bool) {
        #expect(OverviewOptimizeAction.isWorthSaying(saved: saved, of: size) == expected)
    }

    /// The button stays when the gain is too small to say.
    @Test func aGainOfAFewBytesIsNotSaid() async throws {
        let (session, found) = await openedSession(AnalysisFixtures.url("GSHEET-001/pos_wont_open.xlsx"))
        let model = try #require(found)
        await model.settle()
        let context = OptimizeContext(model: model, source: PlanSource(name: "pos_wont_open.xlsx", size: 2_600))

        #expect(OverviewOptimizeAction.isOffered(model))
        #expect(OverviewOptimizeAction.gain(context, localizer: Localizer(language: .ru)) == nil)
        _ = session
    }

    @Test(arguments: ["F-01/pos_xlam_addin.xlam", "F-01/pos_xlsx_stored.xlsx"])
    func thereIsNoButtonWithoutAPlan(fixture: String) async throws {
        let (session, found) = await openedSession(AnalysisFixtures.url(fixture))
        let model = try #require(found)
        await model.settle()

        #expect(!OverviewOptimizeAction.isOffered(model))
        _ = session
    }

    @Test(arguments: ["F-01/neg_random.xlsx", "F-01/neg_lo_encrypted.xlsx"])
    func aRefusedFileHasNoSections(fixture: String) async throws {
        let screen = try await analyzed(fixture, .en)

        #expect(screen.sections(withOptimization: true).isEmpty)
    }
}
