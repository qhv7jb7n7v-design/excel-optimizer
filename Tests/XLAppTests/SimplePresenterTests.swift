import Foundation
import Testing
import XLModules
import XLReport

@testable import XLApp
@testable import XLCore

private let pack = opportunityID("PKG-001")
private let chain = opportunityID("PKG-003")
private let preview = opportunityID("META-001.thumbnail")
private let cells = opportunityID("RANGE-001")
private let lineStyles = opportunityID("RANGE-002")
private let styles = opportunityID("STYLE-003")
private let links = opportunityID("LINK-001")

private func question(
    _ kind: SimpleQuestion.Kind, _ ids: Set<OpportunityID> = [], grants: Set<WriteConfirmation> = [],
    saves: Int64? = nil, fixes: Bool = false, count: Int = 0, links: Int = 0, warnings: Set<String> = []
) -> SimpleQuestion {
    SimpleQuestion(
        id: kind == .fromAdvanced ? "adv.\(ids.first?.rawValue ?? "")" : "\(kind)", kind: kind, opportunities: ids,
        grants: grants, savedBytes: saves, isRequired: kind == .signature, fixesOpening: fixes, count: count,
        links: links, warnings: warnings)
}

private let signature = question(.signature, grants: [.signedPackage])

private func simplePlan(
    _ automatic: Set<OpportunityID> = [pack], _ questions: [SimpleQuestion] = [], advancedBytes: Int64 = 0
) -> SimplePlan {
    SimplePlan(
        automatic: automatic, questions: questions, advancedOnly: [], advancedOnlyBytes: advancedBytes)
}

private func card(_ id: OpportunityID, bytes: Int64, isSelected: Bool = true, _ language: ReportLanguage) -> PlanCard {
    PlanCard(
        id: id, title: PlanPresenter(language: language).cardTitle(id), summary: "First. Second.", risk: .low,
        riskLabel: "", isSelected: isSelected, isEnabled: true,
        figure: PlanFigure(
            text: "\u{2212}\(bytes)", bytes: bytes, isApproximate: false, isIfSelected: false, spoken: ""),
        detail: nil, counts: [], warning: nil, code: "", spoken: "", spokenState: "")
}

private func planScreen(
    _ cards: [PlanCard], result: Int64 = 5_100_000, status: PlanEstimateStatus = .exact, canSave: Bool = true,
    isLocked: Bool = false, banners: [PlanBanner] = []
) -> PlanScreen {
    let total = PlanTotal(
        status: status, sourceSize: 8_400_000, resultSize: result, sizesText: "A → B", savedText: "",
        statusText: "status", overheadText: nil, selectedText: nil, grossText: nil, sharedNote: nil, spoken: "")
    return PlanScreen(
        availability: .plan, sourceLine: "", banners: banners, signedNote: nil, cards: cards, notOffered: [],
        notDone: [], total: total, risk: nil, riskText: nil, isLocked: isLocked, canSave: canSave, saveHint: nil)
}

private func policy(
    _ verdict: ContainerVerdict = .spreadsheet, _ blockers: [WriteBlocker] = []
) -> FormatPolicy {
    FormatPolicy(verdict: verdict, canAnalyze: true, writeScope: .full, writeBlockers: blockers)
}

@MainActor private func report(_ fixture: String, _ language: ReportLanguage) async throws -> ReportScreen {
    let folder = try Workfolder()
    defer { folder.remove() }
    let (session, _) = await openedSession(try folder.copy(fixture))
    guard case .report(let result) = session.state else { throw ExportError.noReport }
    return ReportPresenter(language: language).screen(result)
}

/// The same report with the problem that Excel may not open the workbook.
private func mayNotOpen(_ report: ReportScreen, _ rows: [ReportProblemRow]? = nil) -> ReportScreen {
    let opening = ReportProblemTopic(topic: .opening, title: "", rows: rows ?? report.problems.first?.rows ?? [])
    return ReportScreen(
        verdict: report.verdict, file: report.file, sections: [], errorCount: 0, warningCount: 0, noteCount: 0,
        findingsSummary: "", findingGroups: [], problems: [opening], noteGroups: [], heaviest: [], weightMap: nil,
        structure: nil, images: nil, styles: nil)
}

/// Words that the simple view never says (design 6.1, section 3).
private func jargon(in value: Any) throws -> [String] {
    let code = try Regex("[A-Z]+-[0-9]{3}")
    return planStrings(of: value).filter { text in
        ["операци", "operation", "риск", "calcChain"].contains { text.localizedCaseInsensitiveContains($0) }
            || text.firstMatch(of: code) != nil
    } + planRawKeys(in: value)
}

@MainActor @Suite(.serialized) struct SimplePresenterTests {
    private nonisolated static let languages = ReportLanguage.allCases

    // MARK: What was found

    @Test func theFormatDecidesFirst() {
        let presenter = SimplePresenter(language: .ru)
        func finding(_ policy: FormatPolicy) -> SimpleFinding {
            presenter.finding(policy: policy, unavailable: nil, screen: nil, plan: nil)
        }
        #expect(finding(policy()) == .loading)
        #expect(finding(policy(.legacyXls)) == .refused(.legacyXls))
        #expect(finding(policy(.encrypted)) == .refused(.encrypted))
        #expect(finding(policy(.notSpreadsheet)) == .refused(.notSpreadsheet))
        #expect(finding(policy(.corrupted)) == .refused(.corrupted))
        #expect(finding(policy(.unsupported)) == .refused(.unsupported))
        #expect(finding(policy(.spreadsheet, [.addIn, .extensionMismatch])) == .refused(.addIn))
        #expect(finding(policy(.spreadsheet, [.extensionMismatch, .unaccountedBytes])) == .refused(.wrongExtension))
        #expect(finding(policy(.spreadsheet, [.crcMismatchInSource])) == .refused(.corrupted))
        #expect(finding(policy(.spreadsheet, [.unaccountedBytes])) == .refused(.analysisOnly))
    }

    /// 8.4 MB in the plan: a percent is 84 KB, so there the ten kilobytes decide.
    @Test func aCopyForAlmostNothingIsNotOffered() throws {
        let presenter = SimplePresenter(language: .ru)
        let packed = card(pack, bytes: 10, .ru)
        func finding(
            _ screen: PlanScreen, _ plan: SimplePlan? = nil, _ threshold: SimpleQuestions.Threshold = .standard
        )
            -> SimpleFinding
        {
            presenter.finding(
                policy: policy(), unavailable: nil, screen: screen, plan: plan ?? simplePlan(), threshold: threshold)
        }
        let little = planScreen([packed], result: 8_400_000 - 9_999)
        #expect(finding(little) == .compact)
        #expect(finding(little, simplePlan([pack], [signature])) == .compact)
        #expect(finding(planScreen([packed], result: 8_400_000 - 10_000)) == .optimizable)
        #expect(finding(little, nil, .zero) == .optimizable)
        // the figure may still change, or it is not that of everything taken without asking
        #expect(finding(planScreen([packed], result: 8_399_998, status: .refining)) == .optimizable)
        #expect(finding(planScreen([packed], result: 8_399_998, status: .rough)) == .optimizable)
        #expect(finding(planScreen([packed], result: 8_399_998, isLocked: true)) == .optimizable)
        let off = card(cells, bytes: 900_000, isSelected: false, .ru)
        #expect(finding(planScreen([packed, off], result: 8_399_998), simplePlan([pack, cells])) == .optimizable)
        // something else than bytes
        #expect(finding(little, simplePlan([pack], [question(.names, fixes: true)])) == .optimizable)
        var faster = simplePlan()
        faster.savesFaster = true
        #expect(finding(little, faster) == .optimizable)
        let failed = PlanBanner(kind: .warning, text: "no figure", details: [])
        #expect(finding(planScreen([packed], result: 8_399_998, banners: [failed])) == .optimizable)

        let standard = SimpleQuestions.Threshold.standard
        #expect(standard.isWorthCopying(saved: 25, sourceSize: 2_500))
        #expect(!standard.isWorthCopying(saved: 2, sourceSize: 2_500))
    }

    @Test func compactIsOnlyWhatHasNothingToTakeAndNothingToAsk() throws {
        let presenter = SimplePresenter(language: .ru)
        func finding(
            _ screen: PlanScreen?, _ plan: SimplePlan? = simplePlan(), unavailable: OptimizeUnavailable? = nil
        ) -> SimpleFinding {
            presenter.finding(policy: policy(), unavailable: unavailable, screen: screen, plan: plan)
        }
        let packed = card(pack, bytes: 10, .ru)
        #expect(finding(planScreen([packed])) == .optimizable)
        #expect(finding(nil, nil, unavailable: .nothingOffered(failedModules: [])) == .compact)
        // the exact figure: no gain; the signature is not something to remove, another question is
        let flat = planScreen([packed], result: 8_400_000, canSave: false)
        #expect(finding(flat) == .compact)
        #expect(finding(flat, simplePlan([pack], [signature])) == .compact)
        #expect(finding(flat, simplePlan([pack], [question(.rules)])) == .optimizable)
        // while it is rough or the original is being checked, nothing is known yet
        #expect(finding(planScreen([packed], status: .refining, canSave: false)) == .optimizable)
        #expect(finding(planScreen([packed], canSave: false, isLocked: true)) == .optimizable)
        #expect(finding(planScreen([]), simplePlan([])) == .compact)

        let failed = PlanBanner(kind: .warning, text: "no figure", details: [])
        #expect(finding(planScreen([], banners: [failed]), simplePlan([])) == .noPlan("no figure"))
        let damaged = PlanBanner(kind: .error, text: "", details: [])
        #expect(finding(planScreen([packed], isLocked: true, banners: [damaged])) == .refused(.corrupted))
        guard case .noPlan(let words) = finding(nil, nil, unavailable: .planProblem(.unknownOpportunity(pack))) else {
            Issue.record("an error of the program is not a verdict on the file")
            return
        }
        #expect(!words.isEmpty)
        #expect(try jargon(in: words) == [])
    }

    // MARK: Step 2

    @Test(arguments: languages)
    func whatIsRemovedIsNamedByGainWithTheServiceDataLast(language: ReportLanguage) async throws {
        let l = Localizer(language: language)
        let presenter = SimplePresenter(language: language)
        let report = try await report("PKG-003/pos_calcchain.xlsx", language)
        func will(_ cards: [PlanCard]) -> String? {
            presenter.found(
                .optimizable, plan: simplePlan(Set(cards.map(\.id))), screen: planScreen(cards), report: report,
                hasMacros: false
            ).lines.first?.text
        }
        func lead(_ parts: UIKey...) -> String {
            l.t(.simpleFoundWillLead, [.literal(parts.map { l.t($0) }.joined(separator: ", "))])
        }
        let all = [
            card(chain, bytes: 900, language), card(cells, bytes: 10, language), card(styles, bytes: 20, language),
            card(pack, bytes: 5, language),
        ]
        #expect(will(all) == lead(.simplePartStyles, .simplePartCells, .simplePartService))
        #expect(will([card(cells, bytes: 0, language)]) == lead(.simplePartCells))
        // the preview goes without a word here: it is in the details
        let previewOnly = [card(pack, bytes: 5, language), card(preview, bytes: 7, language)]
        #expect(will(previewOnly) == l.t(.simpleFoundWillPackOnly))
        // what is not selected is not promised
        #expect(
            will([card(pack, bytes: 5, language), card(cells, bytes: 9, isSelected: false, language)])
                == l.t(.simpleFoundWillPackOnly))

        let screen = presenter.found(
            .optimizable, plan: simplePlan([pack, preview]), screen: planScreen(previewOnly), report: report,
            hasMacros: true)
        let exactly = try #require(screen.details.first { $0.title == l.t(.simpleFoundWhatExactly) })
        #expect(exactly.items.map(\.title).contains(l.t(.optimizeOpMeta001ThumbnailTitle)))
        #expect(exactly.items.map(\.text) == ["First.", "First."])
        #expect(screen.lines.map(\.text).contains(l.t(.simpleFoundMacros)))
        #expect(screen.lines.count <= SimpleFoundScreen.lineLimit)
    }

    /// Without a word the step "Permissions" looks lost.
    @Test(arguments: languages)
    func whyNothingIsAsked(language: ReportLanguage) async throws {
        let l = Localizer(language: language)
        let report = try await report("PKG-003/pos_calcchain.xlsx", language)
        func last(_ plan: SimplePlan) -> String? {
            SimplePresenter(language: language).found(
                .optimizable, plan: plan, screen: planScreen([card(pack, bytes: 5, language)]), report: report,
                hasMacros: true
            ).lines.last?.text
        }
        func left(_ bytes: Int64, isMuch: Bool) -> SimplePlan {
            SimplePlan(
                automatic: [pack], questions: [], advancedOnly: [chain], advancedOnlyBytes: bytes,
                hasMoreInAdvanced: isMuch)
        }
        #expect(last(simplePlan([pack])) == l.t(.simpleFoundNoQuestions))
        #expect(last(left(0, isMuch: false)) == l.t(.simpleFoundNoQuestionsLittle))
        #expect(
            last(left(400_000, isMuch: true))
                == l.t(.simpleFoundNoQuestionsMore, [.literal(l.byteCount(400_000))]))
        #expect(last(simplePlan([pack], [question(.rules)])) == l.t(.simpleFoundMacros))
    }

    @Test(arguments: languages)
    func theSizesSayLessOnlyWhenTheCopyIsSmaller(language: ReportLanguage) async throws {
        let l = Localizer(language: language)
        let presenter = SimplePresenter(language: language)
        let report = try await report("PKG-003/pos_calcchain.xlsx", language)
        func sizes(_ result: Int64, _ status: PlanEstimateStatus) throws -> SimpleSizes {
            try #require(
                presenter.found(
                    .optimizable, plan: simplePlan(),
                    screen: planScreen([card(pack, bytes: 1, language)], result: result, status: status),
                    report: report, hasMacros: false
                ).sizes)
        }
        let percent = language == .ru ? "39\u{A0}%" : "39%"
        let exact = try sizes(5_100_000, .exact)
        #expect(
            exact.less == l.t(.simpleFoundLess, [.literal(l.byteCount(3_300_000)), .literal(percent)]))
        #expect(exact.status == nil && exact.sizes == "A → B")
        #expect(exact.spoken.contains(l.byteCount(3_300_000)))
        let rough = try sizes(5_100_000, .refining)
        #expect(rough.status == "status" && rough.spoken != exact.spoken)
        #expect(try sizes(8_400_000, .exact).less == nil)
        #expect(try sizes(8_500_000, .exact).less == nil)
        #expect(try sizes(8_399_000, .exact).less?.contains("<\u{A0}1") == true)
        #expect(try sizes(1, .exact).less?.contains("100") == false)
    }

    /// Excel may not open the workbook: that and the reason come first, then whether the copy helps, then the size.
    @Test(arguments: languages)
    func theReasonComesBeforeTheSize(language: ReportLanguage) async throws {
        let l = Localizer(language: language)
        let presenter = SimplePresenter(language: language)
        let report = try await report("NAME-001/pos_ref_error.xlsx", language)
        let book = mayNotOpen(report)
        for (fixes, might) in [(true, false), (false, true), (false, false)] {
            var names = question(.names, fixes: fixes, count: 1)
            names.mightFixOpening = might
            func found(_ report: ReportScreen) -> SimpleFoundScreen {
                presenter.found(
                    .optimizable, plan: simplePlan([pack], [names]),
                    screen: planScreen([card(pack, bytes: 1, language)]), report: report, hasMacros: true)
            }
            let (screen, usual) = (found(book), found(report))
            #expect(usual.opening == nil && usual.sizeTitle == nil)
            #expect(screen.title == l.t(.simpleFoundMayNotOpenTitle) && screen.sizeTitle == usual.title)
            #expect(screen.sizes == usual.sizes && screen.lines == usual.lines)
            let words =
                fixes
                ? l.t(.simpleFoundMayNotOpenFixable)
                : might ? l.t(.simpleFoundMayNotOpenMaybe) : l.string("problem.opening.note")
            #expect(screen.opening?.outcome == words)
            let row = try #require(book.problems.first?.rows.first)
            #expect(screen.opening?.reasons.first?.title == row.wordings.first ?? row.finding.message)
            #expect(screen.problemAction == nil)
        }
    }

    /// Two reasons are on the screen, of different kinds if there are; the rest is counted and stands under them.
    @Test(arguments: languages)
    func theOtherReasonsAreCounted(language: ReportLanguage) async throws {
        let l = Localizer(language: language)
        let report = try await report("NAME-001/pos_ref_error.xlsx", language)
        func row(_ id: Int, _ wordings: [String], advice: String, unlisted: Int = 0) -> ReportProblemRow {
            ReportProblemRow(
                finding: ReportFindingRow(
                    id: id, severity: .warning, message: "head \(id)", code: "", module: "", objects: []),
                wordings: wordings, why: nil, advice: ReportFact(id: "advice", label: "", value: advice), fix: nil,
                unlisted: unlisted)
        }
        func opening(_ rows: [ReportProblemRow]) throws -> SimpleOpening {
            let screen = SimplePresenter(language: language).found(
                .compact, plan: simplePlan(), screen: nil, report: mayNotOpen(report, rows), hasMacros: false)
            #expect(screen.details.isEmpty, "said twice")
            return try #require(screen.opening)
        }
        let one = try opening([row(1, [], advice: "a")])
        #expect(one.reasons.map(\.title) == ["head 1"] && one.reasons.map(\.text) == ["a"] && one.more == nil)

        // the same on two sheets: the advice once, under both
        let twice = try opening([row(1, ["x", "y"], advice: "a")])
        #expect(twice.reasons.map(\.title) == ["x", "y"] && twice.reasons.map(\.text) == [nil, "a"])
        #expect(twice.more == nil)

        let many = try opening([
            row(1, ["x", "y", "and more: 5"], advice: "a", unlisted: 5), row(2, [], advice: "b"),
            row(3, [], advice: "c"),
        ])
        #expect(many.reasons.map(\.title) == ["x", "head 2"] && many.reasons.map(\.text) == ["a", "b"])
        let more = try #require(many.more)
        #expect(more.title == l.t(.simpleFoundMayNotOpenMore, [.integer(7)]), "one kind, one sheet and five more")
        #expect(more.items.map(\.title) == ["head 3", "y", "and more: 5"])
        #expect(more.items.map(\.text) == ["c", nil, "a"])
    }

    /// A workbook of the module A-09, as it is analysed: the sheet, the cells and the advice are on the screen.
    @Test(arguments: languages)
    func aRealReasonNamesItsPlace(language: ReportLanguage) async throws {
        let report = try await report("A-09/pos_formula_arguments.xlsx", language)
        let screen = SimplePresenter(language: language).found(
            .compact, plan: simplePlan(), screen: nil, report: report, hasMacros: false)
        let reasons = try #require(screen.opening).reasons
        #expect(screen.sizeTitle == Localizer(language: language).t(.simpleCompactTitle))
        #expect(reasons.first?.title.contains(try Regex("[A-Z]+[0-9]+")) == true, "\(reasons)")
        #expect(reasons.last?.text?.isEmpty == false)
        #expect(!screen.details.flatMap(\.items).map(\.title).contains(reasons[0].title))
    }

    @Test(arguments: languages)
    func theProblemsAreListedWithAdvice(language: ReportLanguage) async throws {
        let l = Localizer(language: language)
        let report = try await report("A-02/pos_sheet_states.xlsx", language)
        let rows = report.problems.flatMap(\.rows)
        try #require(!rows.isEmpty)
        for finding in [SimpleFinding.refused(.analysisOnly), .compact, .noPlan("words"), .optimizable] {
            let screen = SimplePresenter(language: language).found(
                finding, plan: simplePlan(), screen: planScreen([]), report: report, hasMacros: false)
            let wrong = try #require(
                screen.details.first { $0.title == l.t(.simpleFoundWhatWrong, [.integer(Int64(rows.count))]) })
            #expect(wrong.items.map(\.title) == rows.map(\.finding.message))
            #expect(wrong.items.map(\.text) == rows.map { $0.advice?.value })
        }
    }

    @Test(arguments: languages)
    func theOtherStatesHaveTheirWords(language: ReportLanguage) async throws {
        let l = Localizer(language: language)
        let presenter = SimplePresenter(language: language)
        let report = try await report("PKG-003/pos_calcchain.xlsx", language)
        func found(_ finding: SimpleFinding) -> SimpleFoundScreen {
            presenter.found(
                finding, plan: simplePlan(advancedBytes: 400_000), screen: nil, report: report, hasMacros: false)
        }
        let reasons = SimpleRefusal.allCases.map { found(.refused($0)) }
        #expect(reasons.allSatisfy { $0.title == l.t(.simpleRefusedTitle) && $0.sizes == nil })
        #expect(Set(reasons.compactMap(\.lines.first?.text)).count == SimpleRefusal.allCases.count)
        #expect(try jargon(in: reasons.map(\.lines)) == [])
        #expect(found(.loading).title == l.t(.optimizeLoading))
        #expect(found(.noPlan("words")).lines.map(\.text) == ["words"])
        // compact, but the advanced view has something: it is not hidden
        #expect(found(.noPlan("words")).title == l.t(.simpleNoPlanTitle))
        let compact = found(.compact)
        #expect(compact.lines.map(\.text) == [l.t(.simpleCompactAlmost)])
        let whole = presenter.found(.compact, plan: simplePlan(), screen: nil, report: report, hasMacros: false)
        #expect(whole.lines.map(\.text) == [l.t(.simpleCompactText)])
        #expect(compact.title == l.t(.simpleCompactTitle))
        #expect(compact.details.last?.items.first?.title.contains(l.byteCount(400_000)) == true)
    }

    // MARK: Step 3

    /// Every confirmation that may be among the grants of a question has its consequence in the text of the question.
    @Test(arguments: languages)
    func theTextNamesEverythingTheTickConsentsTo(language: ReportLanguage) {
        let l = Localizer(language: language)
        let presenter = SimplePresenter(language: language)
        let warnings = ConfirmationPresenter(language: language)
        // the words of the question that say it; for any other confirmation those of the card
        func own(_ kind: SimpleQuestion.Kind, _ confirmation: WriteConfirmation) -> UIKey? {
            switch (kind, confirmation) {
            case (_, .signedPackage): .simpleQSignedText
            case (.names, .definedNameRemoval): .simpleQNamesText
            case (.plainNames, .definedNameRemoval), (.plainNames, .plainNameRemoval): .simpleQPlainNamesText
            case (.futureFormat, .futureInputFormat): .simpleQFormatText
            case (.futureFormat, .usedRangeChange): .simpleQFormatMacros
            case (.blankSheets, .blankSheetFormats): .simpleQBlankText
            case (.blankSheets, .usedRangeChange), (.styleMerge, .usedRangeChange): .simpleQFormatMacros
            case (.styleMerge, .namedStyleMerge): .simpleQMergeText
            case (.styleMerge, .macrosMayUseStyleNames): .simpleQMergeMacros
            case (.rules, .conditionalFormatMerge): .simpleQRulesText
            case (.printer, .printerSettingsReset): .simpleQPrinterText
            case (.macros, .usedRangeChange): .simpleQMacrosCells
            case (.macros, .macrosMayUseStyleNames): .simpleQMacrosStyles
            default: nil
            }
        }
        let kinds: [SimpleQuestion.Kind] = [
            .signature, .names, .plainNames, .futureFormat, .blankSheets, .rules, .styleMerge, .printer, .macros,
            .fromAdvanced,
        ]
        for kind in kinds {
            for confirmation in WriteConfirmation.allCases {
                let asked = question(kind, [links], grants: [confirmation], count: 3)
                let text = presenter.consequence(asked, screen: nil, hasMacros: true)
                let words = own(kind, confirmation).map { l.t($0) } ?? warnings.warning(confirmation, sheets: 3)
                #expect(words.map(text.contains) == true, "\(kind) \(confirmation): \(text)")
            }
            let all = presenter.consequence(
                question(kind, grants: Set(WriteConfirmation.allCases), count: 3), screen: nil, hasMacros: true)
            for confirmation in WriteConfirmation.allCases {
                let words = own(kind, confirmation).map { l.t($0) } ?? warnings.warning(confirmation, sheets: 3)
                #expect(words.map(all.contains) == true, "\(kind) \(confirmation)")
            }
        }
    }

    /// The same for real operations: with the card of the plan, which also says what the search could not see.
    @Test(arguments: [
        "NAME-001/pos_groups_all.xlsx", "LINK-001/pos_after_names.xlsx", "META-001/pos_printer_settings.xlsx",
        "RANGE-002/pos_macro_book.xlsm", "RANGE-003/pos_fragments.xlsx", "STYLE-002/pos_merge_basic.xlsx",
    ])
    func aChoiceOfTheAdvancedViewKeepsTheWarningOfItsCard(fixture: String) async throws {
        guard FileManager.default.fileExists(atPath: AnalysisFixtures.url(fixture).path) else {
            Issue.record("no fixture \(fixture)")
            return
        }
        let book = try await PlannedBook(fixture, optimizers: ModuleCatalog.optimizers05)
        let screen = PlanPresenter(language: .ru).screen(await book.input())
        let warnings = ConfirmationPresenter(language: .ru)
        let asked = book.proposal.opportunities.filter { !$0.confirmations.isEmpty }
        try #require(!asked.isEmpty)
        for opportunity in asked {
            let question = question(.fromAdvanced, [opportunity.id], grants: Set(opportunity.confirmations))
            let shown = SimplePresenter(language: .ru).permissions(
                simplePlan([pack], [question]), selection: [opportunity.id], isSignatureTicked: false,
                showsSignatureHint: false, screen: screen, hasMacros: false)
            let row = try #require(shown.advanced.first)
            #expect(shown.questions.isEmpty && shown.advancedTitle != nil && row.isOn)
            #expect(row.title == PlanPresenter(language: .ru).cardTitle(opportunity.id))
            let sheets = book.proposal.printerSheetCount(for: [opportunity.id])
            for confirmation in opportunity.confirmations {
                let words = try #require(warnings.warning(confirmation, sheets: sheets))
                #expect(row.text.contains(words), "\(opportunity.id): \(row.text)")
            }
            if let card = screen.cards.first(where: { $0.id == opportunity.id }) {
                #expect(row.text == card.warning)
            }
            #expect(try jargon(in: row) == [])
        }
    }

    @Test(arguments: languages)
    func theQuestionsReadAsTheirKind(language: ReportLanguage) throws {
        let l = Localizer(language: language)
        let presenter = SimplePresenter(language: language)
        func row(_ question: SimpleQuestion, hasMacros: Bool = false) throws -> SimpleQuestionRow {
            try #require(
                presenter.permissions(
                    simplePlan([], [question]), selection: [links], isSignatureTicked: false,
                    showsSignatureHint: false, screen: nil, hasMacros: hasMacros
                ).questions.first)
        }
        // an operation was left out after an error, and nobody has counted the rest
        #expect(
            try row(question(.names, [links], grants: [.definedNameRemoval])).title
                == l.t(.optimizeConfirmDefinedNameRemovalTitle))
        let both = try row(
            question(
                .names, [links], grants: [.definedNameRemoval, .externalLinkRemoval], saves: 900_000, fixes: true,
                count: 12, links: 2))
        #expect(both.title == l.t(.simpleQNamesTitleWithLinks, [.integer(12), .integer(2)]))
        #expect(both.text.contains(l.t(.optimizeWarnExternalLinkRemoval)))
        #expect(both.text.contains(l.t(.simpleQNamesFixes)))
        #expect(both.figure == "\u{2212}" + l.byteCount(900_000) && both.isOn)
        #expect(both.spoken.hasPrefix(both.title) && both.spoken.contains(both.text))
        #expect(both.spoken.hasSuffix(l.t(.optimizeFigureSpokenSaves, [.literal(l.byteCount(900_000))])))

        let names = try row(question(.names, grants: [.definedNameRemoval], saves: 0, count: 5))
        #expect(names.title == l.t(.simpleQNamesTitle, [.integer(5)]) && names.figure == nil && !names.isOn)
        #expect(names.text == l.t(.simpleQNamesText))
        // only links: the words about cell names would be about something else
        let alone = try row(question(.names, [links], grants: [.externalLinkRemoval], links: 1))
        #expect(alone.title == l.t(.optimizeOpLink001Title))
        #expect(alone.text == l.t(.optimizeWarnExternalLinkRemoval))
        #expect(try row(question(.printer, count: 4)).title == l.t(.simpleQPrinterTitle, [.integer(4)]))
        #expect(try row(question(.rules)).title == l.t(.optimizeOpRange003Title))

        // what only a workbook with macros may lose
        let named = question(.names, grants: [.definedNameRemoval], count: 5)
        #expect(try row(named, hasMacros: true).text.hasSuffix(l.t(.simpleQNamesMacros)))
        #expect(
            !(try row(question(.names, [links], links: 1), hasMacros: true).text.contains(l.t(.simpleQNamesMacros))))
        #expect(try row(question(.rules), hasMacros: true).text.hasSuffix(l.t(.simpleQRulesMacros)))
        #expect(try row(question(.rules)).text == l.t(.simpleQRulesText))
    }

    /// Everything the sheet of the advanced view warns about is in the text of the question, on every fixture: the
    /// confirmations and what the modules could not see. The words may be other, so this table pairs them.
    @Test(arguments: [
        "META-001", "PKG-001", "PKG-003", "NAME-001", "LINK-001", "RANGE-001", "RANGE-002", "RANGE-003", "STYLE-002",
        "STYLE-003", "A-08", "A-09",
    ])
    func theQuestionWarnsAboutAllThatTheSheetDoes(folder: String) async throws {
        func words(_ code: String, _ kind: SimpleQuestion.Kind) -> UIKey? {
            switch (code, kind) {
            case ("NAME-001.vba", .names), ("NAME-001.vba", .plainNames): .simpleQNamesMacros
            case ("LINK-001.vba", .names), ("LINK-001.vba", .plainNames): .simpleQLinksMacros
            case ("NAME-001.indirect", .names), ("NAME-001.indirect", .plainNames): .simpleQNamesFormulas
            case ("NAME-001.powerQuery", .names), ("NAME-001.powerQuery", .plainNames): .simpleQNamesQueries
            case ("NAME-001.activeXBinary", .names), ("LINK-001.activeXBinary", .names),
                ("LINK-001.activeXBinary", .plainNames),
                ("NAME-001.activeXBinary", .plainNames):
                .simpleQNamesControls
            case ("NAME-001.vbaUnreadable", .names), ("NAME-001.vbaUnreadable", .plainNames),
                ("LINK-001.vbaUnreadable", .names), ("LINK-001.vbaUnreadable", .plainNames),
                ("STYLE-003.vbaUnreadable", .macros), ("STYLE-002.vbaUnreadable", .styleMerge):
                .simpleQMacrosUnread
            case ("STYLE-003.vba", .macros): .simpleQMacrosStyles
            case ("STYLE-002.vba", .styleMerge): .simpleQMergeMacros
            default: nil
            }
        }
        func words(_ confirmation: WriteConfirmation, _ kind: SimpleQuestion.Kind) -> UIKey? {
            switch (confirmation, kind) {
            case (.definedNameRemoval, .names): .simpleQNamesText
            case (.definedNameRemoval, .plainNames), (.plainNameRemoval, .plainNames): .simpleQPlainNamesText
            case (.externalLinkRemoval, .names), (.externalLinkRemoval, .plainNames): .optimizeWarnExternalLinkRemoval
            case (.futureInputFormat, .futureFormat): .simpleQFormatText
            case (.usedRangeChange, .futureFormat): .simpleQFormatMacros
            case (.usedRangeChange, .macros): .simpleQMacrosCells
            case (.macrosMayUseStyleNames, .macros): .simpleQMacrosStyles
            case (.blankSheetFormats, .blankSheets): .simpleQBlankText
            case (.usedRangeChange, .blankSheets), (.usedRangeChange, .styleMerge): .simpleQFormatMacros
            case (.namedStyleMerge, .styleMerge): .simpleQMergeText
            case (.macrosMayUseStyleNames, .styleMerge): .simpleQMergeMacros
            case (.conditionalFormatMerge, .rules): .simpleQRulesText
            case (.printerSettingsReset, .printer): .simpleQPrinterText
            case (.signedPackage, .signature): .simpleQSignedText
            default: nil
            }
        }
        let l = Localizer(language: .ru)
        let presenter = SimplePresenter(language: .ru)
        let sheet = ConfirmationPresenter(language: .ru)
        let files = try FileManager.default.contentsOfDirectory(
            at: AnalysisFixtures.url(folder), includingPropertiesForKeys: nil
        ).filter { $0.pathExtension.hasPrefix("xl") }
        for file in files {
            guard
                let book = try? await PlannedBook(
                    folder + "/" + file.lastPathComponent, optimizers: ModuleCatalog.optimizers05),
                book.proposal.canWrite
            else { continue }
            let all = Set(book.proposal.opportunities.filter { $0.risk != .high }.map(\.id))
            let screen = PlanPresenter(language: .ru).screen(await book.input(selection: all))
            for selection in [[], all] {
                let plan = SimpleQuestions.plan(
                    proposal: book.proposal, selection: selection, separate: [:], sourceSize: book.size, opening: [],
                    threshold: .zero)
                for question in plan.questions {
                    let text = presenter.consequence(question, screen: screen, hasMacros: false)
                    let place = "\(file.lastPathComponent), \(question.id)"
                    if question.kind == .fromAdvanced {
                        // the card has them in the words of the sheet; the names have one card for all groups
                        guard question.opportunities.allSatisfy({ $0.rawValue.hasPrefix("NAME-001.") }) else {
                            for warning in sheet.warnings(of: book.proposal, selection: question.opportunities) {
                                #expect(text.contains(warning), "\(place): \(warning)")
                            }
                            continue
                        }
                    }
                    let modules = Set(question.opportunities.map { $0.rawValue.prefix { $0 != "." } })
                    let codes = book.proposal.findings.filter {
                        PlanPresenter.isBookWarning($0) && modules.contains($0.code.rawValue.prefix { $0 != "." })
                    }.map(\.code.rawValue)
                    let kind = question.kind == .fromAdvanced ? .names : question.kind
                    for code in codes {
                        // of macros that were read in part the worse is said: what they need is not known
                        let isUnread = code.hasSuffix(".vba") && codes.contains(code + "Unreadable")
                        let key = try #require(
                            words(isUnread ? code + "Unreadable" : code, kind), "\(place): \(code) has no words")
                        #expect(text.contains(l.t(key)), "\(place): \(code)")
                    }
                    let required = Set(
                        book.proposal.opportunities.filter { question.opportunities.contains($0.id) }
                            .flatMap(\.confirmations))
                    for confirmation in required {
                        let key = words(confirmation, question.kind)
                        let said = key.map { l.t($0) } ?? sheet.warning(confirmation, sheets: question.count)
                        #expect(key != nil || question.kind == .fromAdvanced, "\(place): \(confirmation)")
                        #expect(said.map(text.contains) == true, "\(place): \(confirmation)")
                    }
                }
            }
        }
    }

    /// The other way round: no words about what the workbook does not have.
    @Test(arguments: languages)
    func theQuestionDoesNotWarnInVain(language: ReportLanguage) {
        let l = Localizer(language: language)
        let presenter = SimplePresenter(language: language)
        func text(_ question: SimpleQuestion, hasMacros: Bool = false) -> String {
            presenter.consequence(question, screen: nil, hasMacros: hasMacros)
        }
        let names: Set<WriteConfirmation> = [.definedNameRemoval]
        #expect(text(question(.names, grants: names, count: 1)) == l.t(.simpleQNamesText))
        let unread = question(
            .names, grants: names.union([.externalLinkRemoval]), count: 1, links: 1,
            warnings: ["NAME-001.vbaUnreadable", "LINK-001.vbaUnreadable"])
        // said once, and instead of what a macro that was read may do
        #expect(
            text(unread, hasMacros: true)
                == [.simpleQNamesText, .optimizeWarnExternalLinkRemoval, .simpleQMacrosUnread].map { l.t($0) }
                .joined(separator: " "))
        #expect(
            text(question(.names, grants: [.externalLinkRemoval], links: 1), hasMacros: true)
                == l.t(.optimizeWarnExternalLinkRemoval) + " " + l.t(.simpleQLinksMacros))
        #expect(
            text(question(.macros, grants: [.usedRangeChange]))
                == l.t(.simpleQMacrosCells) + " " + l.t(.simpleQMacrosText))
        #expect(
            text(question(.macros, grants: [.macrosMayUseStyleNames], warnings: ["STYLE-003.vbaUnreadable"]))
                == [.simpleQMacrosStyles, .simpleQMacrosText, .simpleQMacrosUnread].map { l.t($0) }
                .joined(separator: " "))
    }

    /// Only the broken names were ticked in the advanced view: the row speaks of them, and without the tick of all.
    @Test func aTickedPartIsShownAsItIs() async throws {
        let l = Localizer(language: .ru)
        let folder = try Workfolder()
        defer { folder.remove() }
        let (_, opened) = await openedSession(try folder.copy("A-08/pos_lost_in_names.xlsx"))
        let model = try #require(opened)
        await model.settle()
        let proposal = try #require(model.proposal)
        model.select([opportunityID("NAME-001.broken")], true)
        let plan = SimpleQuestions.plan(
            proposal: proposal, selection: model.selection, separate: model.separate, sourceSize: 9_000,
            opening: model.opening, threshold: .zero)
        func row(_ selection: Set<OpportunityID>) -> SimpleQuestionRow? {
            SimplePresenter(language: .ru).permissions(
                plan, selection: selection, isSignatureTicked: false, showsSignatureHint: false, screen: nil,
                hasMacros: false
            ).questions.first
        }
        let part = try #require(row(model.selection))
        let whole = try #require(row([pack]))
        let removed = try #require(proposal.opportunities.first { $0.id.rawValue == "NAME-001.broken" })
            .changeSet.book?.basis.candidates.count { $0.group == .broken }
        #expect(part.isOn && part.title == l.t(.simpleQNamesTitle, [.integer(Int64(removed ?? 0))]))
        #expect(!whole.isOn && whole.title != part.title)
        #expect(!part.text.contains(l.t(.optimizeWarnExternalLinkRemoval)))
        #expect(whole.text.contains(l.t(.optimizeWarnExternalLinkRemoval)))
    }

    /// The exact figures came while the questions were on the screen: the model does not select the operation any more.
    @Test(arguments: languages)
    func aUselessQuestionSaysWhyItCannotBeTicked(language: ReportLanguage) throws {
        let l = Localizer(language: language)
        let presenter = SimplePresenter(language: language)
        let printer = question(
            .printer, [opportunityID("META-001.printerSettings")], grants: [.printerSettingsReset], saves: 9, count: 2)
        func screen(_ useless: [String]) -> PlanScreen {
            PlanScreen(
                availability: .plan, sourceLine: "", banners: [], signedNote: nil, cards: [],
                notOffered: useless.enumerated().map {
                    PlanNote(id: $0.offset, text: "", code: $0.element, objects: [])
                },
                notDone: [], total: nil, risk: nil, riskText: nil, isLocked: false, canSave: false, saveHint: nil)
        }
        func row(_ screen: PlanScreen) throws -> SimpleQuestionRow {
            try #require(
                presenter.permissions(
                    simplePlan([], [printer]), selection: [], isSignatureTicked: false, showsSignatureHint: false,
                    screen: screen, hasMacros: false
                ).questions.first)
        }
        let off = try row(screen(["META-001.printerSettings"]))
        #expect(!off.isEnabled && !off.isOn && off.figure == nil && off.text == l.t(.simpleQUseless))
        #expect(off.id == printer.id && off.title == l.t(.simpleQPrinterTitle, [.integer(2)]))
        #expect(off.spoken.contains(off.text))
        let on = try row(screen(["PKG-003"]))
        #expect(on.isEnabled && on.text == l.t(.simpleQPrinterText))

        func notice(_ screen: PlanScreen) -> String? {
            presenter.chrome(
                SimpleChromeInput(
                    step: .permissions, finding: .optimizable, plan: simplePlan([], [printer]), screen: screen,
                    fileName: "a.xlsx", notice: nil, excelFailure: nil)
            ).notice
        }
        #expect(notice(screen(["META-001.printerSettings"])) == l.t(.simplePermNothingLeft))
        #expect(notice(screen([])) == l.t(.simplePermNothingYet))
    }

    /// Sheets of Excel 4 macros are macros without a project of VBA.
    @Test(arguments: [
        ("RANGE-001/neg_macro_sheet.xlsx", true), ("NAME-001/neg_macro_sheet_run.xlsm", true),
        ("RANGE-001/pos_macro_book.xlsm", true), ("NAME-001/pos_ref_error.xlsx", false),
    ])
    func whatCountsAsMacros(fixture: String, hasMacros: Bool) async throws {
        #expect(SimplePresenter.hasMacros(try await report(fixture, .ru)) == hasMacros)
    }

    /// The plan is there, and a module has failed: said on the screen, and never pushed out by the other lines.
    @Test(arguments: languages)
    func aFailedModuleIsNotHidden(language: ReportLanguage) async throws {
        let report = try await report("PKG-003/pos_calcchain.xlsx", language)
        let banner = PlanBanner(kind: .warning, text: "no figure", details: [])
        func found(_ report: ReportScreen, hasMacros: Bool) -> SimpleFoundScreen {
            SimplePresenter(language: language).found(
                .optimizable, plan: simplePlan(),
                screen: planScreen([card(pack, bytes: 1, language)], banners: [banner]),
                report: report, hasMacros: hasMacros)
        }
        let line = try #require(found(report, hasMacros: true).lines.last)
        #expect(line.kind == .warning && line.text == "no figure")
        let full = found(mayNotOpen(report), hasMacros: true)
        #expect(full.lines.last == line && full.lines.count <= SimpleFoundScreen.lineLimit)
    }

    /// Nothing can be saved, but that Excel may not open the workbook is still said, and nothing about a copy is.
    @Test(arguments: languages)
    func aRefusedWorkbookThatMayNotOpenSaysSo(language: ReportLanguage) async throws {
        let title = Localizer(language: language).t(.simpleFoundMayNotOpenTitle)
        let report = try await report("NAME-001/pos_ref_error.xlsx", language)
        for finding in [SimpleFinding.refused(.analysisOnly), .noPlan("why"), .loading] {
            func found(_ report: ReportScreen) -> SimpleFoundScreen {
                SimplePresenter(language: language).found(
                    finding, plan: nil, screen: nil, report: report, hasMacros: false)
            }
            let (screen, usual) = (found(mayNotOpen(report)), found(report))
            #expect(screen.title == title && screen.sizeTitle == usual.title && screen.lines == usual.lines)
            #expect(screen.opening?.reasons.isEmpty == false && screen.opening?.outcome == nil)
        }
    }

    /// "Already compact, no reason to save" is not said when the advanced view has much to give.
    @Test(arguments: languages)
    func muchIsLeftForTheAdvancedView(language: ReportLanguage) async throws {
        let l = Localizer(language: language)
        let report = try await report("PKG-003/pos_calcchain.xlsx", language)
        var plan = simplePlan(advancedBytes: 30_000_000)
        plan.hasMoreInAdvanced = true
        let screen = SimplePresenter(language: language).found(
            .compact, plan: plan, screen: nil, report: mayNotOpen(report), hasMacros: false)
        #expect(screen.sizeTitle == l.t(.simpleCompactAdvancedTitle))
        #expect(screen.lines.map(\.text) == [l.t(.simplePermMoreAdvanced, [.literal(l.byteCount(30_000_000))])])
        #expect(screen.opening?.outcome == l.string("problem.opening.note"))
        #expect(!screen.details.flatMap(\.items).map(\.title).contains(screen.lines[0].text))
    }

    @Test(arguments: languages)
    func theSignatureIsAskedAboutInItsOwnWay(language: ReportLanguage) throws {
        let l = Localizer(language: language)
        let presenter = SimplePresenter(language: language)
        func screen(_ plan: SimplePlan, ticked: Bool, hint: Bool) -> SimplePermissionsScreen {
            presenter.permissions(
                plan, selection: [], isSignatureTicked: ticked, showsSignatureHint: hint, screen: nil,
                hasMacros: false)
        }
        let only = screen(simplePlan([pack], [signature], advancedBytes: 0), ticked: true, hint: false)
        #expect(only.title == l.t(.simplePermTitleSigned) && only.hint == nil && only.rest == nil)
        #expect(only.questions.first?.isOn == true && only.questions.first?.isRequired == true)
        #expect(only.signatureHint == nil && only.advancedTitle == nil)

        let more = screen(
            simplePlan([pack], [signature, question(.rules)], advancedBytes: 9), ticked: false, hint: true)
        #expect(more.title == l.t(.simplePermTitle) && more.hint == l.t(.simplePermHintRequired))
        let free = screen(simplePlan([pack], [question(.rules)]), ticked: false, hint: false)
        #expect(free.hint == l.t(.simplePermHint))
        #expect(more.questions.first?.isOn == false && more.signatureHint == l.t(.simpleQSignedHint))
        #expect(more.rest?.title == l.t(.simpleMore))
    }

    // MARK: Step 4

    @Test(arguments: languages)
    func theCheckAndTheCommitAreOneStage(language: ReportLanguage) throws {
        let l = Localizer(language: language)
        let presenter = SimplePresenter(language: language)
        for phase in ExecutionPhase.allCases {
            let screen = presenter.copy(
                .writing(WriteProgress(phase: phase, done: 3, total: 4)), plan: nil, hasMacros: false)
            guard case .writing(let writing) = screen else {
                Issue.record("\(phase)")
                continue
            }
            let compares = phase == .validating || phase == .committing
            #expect(writing.stage == (compares ? .comparing : .writing))
            #expect(writing.title == l.t(compares ? .simpleCopyComparing : .simpleCopyWriting))
            #expect(writing.fraction == 0.75 && writing.note == l.t(.simpleCopyReadOnly))
        }
        let unknown = presenter.copy(
            .writing(WriteProgress(phase: .writing, done: 3, total: 0)), plan: nil, hasMacros: false)
        guard case .writing(let writing) = unknown else { return }
        #expect(writing.fraction == nil)
    }

    @Test(arguments: languages)
    func aSavedCopySaysWhatWasCheckedAndWhatWasNot(language: ReportLanguage) async throws {
        let l = Localizer(language: language)
        let presenter = SimplePresenter(language: language)
        let report = try await ReportSample.report()
        let state = try #require(presenter.copyState(.result(report), screen: nil, retry: nil))
        guard case .saved(let saved) = presenter.copy(state, plan: nil, hasMacros: true) else {
            Issue.record("not saved")
            return
        }
        #expect(saved.fileName == "copy.xlsx" && saved.title == l.t(.optimizeResultTitleSaved))
        #expect(saved.sizes.less != nil && saved.sizes.status == nil)
        // no sheet was changed: nothing was compared, and the screen does not say that it was
        let texts = saved.lines.map(\.text)
        #expect(!texts.contains(l.t(.simpleCopyDoneValues)))
        #expect(saved.lines.first?.kind == .passed && texts.contains(l.t(.simpleCopyDoneSource)))
        #expect(texts.contains(l.t(.optimizeResultNotExcel)) && texts.contains(l.t(.simpleCopyDoneMacros)))
        #expect(!texts.contains(l.t(.optimizeResultExcelTemplate)))
        #expect(saved.details.items.count == report.savings.count + 1)
        #expect(try jargon(in: saved) == [])

        let nothing = try #require(presenter.copyState(.nothingToOptimize(report), screen: nil, retry: nil))
        guard case .stopped(let stopped) = presenter.copy(nothing, plan: nil, hasMacros: false) else {
            Issue.record("a copy that was not made")
            return
        }
        #expect(stopped.title == l.t(.optimizeResultTitleNothing))
        #expect(try jargon(in: stopped) == [])
        #expect(presenter.copyState(.plan, screen: nil, retry: nil) == nil)
    }

    private static let difference = OptimizeFailure.execution(
        .semanticsChanged(
            L2Report(
                sheetsChecked: 1,
                differences: [
                    L2Difference(part: PartName(rawValue: "/xl/worksheets/sheet1.xml"), check: .content, row: 5)
                ])))

    @Test(arguments: languages)
    func aFailedCheckOffersTheWayOut(language: ReportLanguage) throws {
        let l = Localizer(language: language)
        let presenter = SimplePresenter(language: language)
        func stopped(_ retry: SimpleRetry?, _ plan: SimplePlan? = nil) throws -> SimpleStopped {
            let screen = presenter.copy(.failed(Self.difference, retry: retry), plan: plan, hasMacros: false)
            guard case .stopped(let stopped) = screen else { throw ExportError.noReport }
            return stopped
        }
        let asked = simplePlan([pack], [question(.futureFormat, [lineStyles]), question(.macros, [cells, styles])])
        let named = try stopped(.without(lineStyles), asked)
        #expect(named.title == l.t(.simpleCopyFailedTitle))
        #expect(named.reason == l.t(.simpleCopyFailedAfter, [.literal(l.t(.simpleQFormatTitle))]))
        #expect(named.assurance?.hasSuffix(l.t(.simpleCopyFailedRest)) == true)
        // one of the two operations of a question: the button leaves out only it
        let one = try stopped(.without(cells), asked)
        #expect(one.reason == l.t(.simpleCopyFailedAfter, [.literal(l.t(.optimizeOpRange001Title))]))

        let packed = try stopped(.packOnly)
        #expect(packed.reason == l.t(.simpleCopyFailedDifference))
        #expect(packed.assurance?.hasSuffix(l.t(.simpleCopyFailedPackOnlyNote)) == true)
        let none = try stopped(nil)
        #expect(none.reason == packed.reason && none.assurance == l.t(.simpleCopyFailedSafe))

        func chrome(_ retry: SimpleRetry?) -> SimpleChromeModel {
            presenter.chrome(
                SimpleChromeInput(
                    step: .copy, finding: .optimizable, plan: asked, screen: nil, fileName: "a.xlsx",
                    copy: .failed(Self.difference, retry: retry)))
        }
        #expect(chrome(.without(cells)).primary?.action == .retry(.without(cells)))
        #expect(chrome(.packOnly).primary?.title == l.t(.simpleCopyFailedRetryPackOnly))
        #expect(chrome(nil).primary == nil && chrome(nil).back?.action == .back)
    }

    @Test(arguments: languages)
    func noErrorSpeaksOfOperationsOrCodes(language: ReportLanguage) throws {
        let presenter = SimplePresenter(language: language)
        let part = PartName(rawValue: "/xl/worksheets/sheet1.xml")
        let l1 = L1Report(
            failures: [L1Failure(.partCRC, .crcMismatch)], partsChecked: 3, duration: Fixed1(rounding: 0))
        let failures: [OptimizeFailure] =
            [
                .targetExtension, .targetIsSource, Self.difference,
            ]
            + [
                .blocked([.addIn]), .blocked([.crcMismatchInSource]), .confirmationMissing([.signedPackage]),
                .plan(.unknownOpportunity(pack)), .targetIsSource, .targetExists, .targetNotRegularFile,
                .diskFull(needed: 52_000_000, available: 3_000_000), .io(errno: 5), .sourceChanged,
                .validationFailed(l1), .cancelled, .sourceNotWritable, .partNotInSource(part),
                .sourcePartUnreadable(part), .replacementDirectoryUnavailable, .unwritable(reason: "PKG-001"),
                .rewriteLengthChanged(part), .rewriteFailed(part, .unparseable),
            ].map { (error: ExecutionError) in OptimizeFailure.execution(error) }
        for failure in failures {
            let screen = presenter.copy(.failed(failure, retry: nil), plan: nil, hasMacros: false)
            guard case .stopped(let stopped) = screen else {
                Issue.record("\(failure)")
                continue
            }
            #expect(!stopped.reason.isEmpty)
            #expect(try jargon(in: stopped) == [], "\(failure)")
        }
        let damaged = presenter.copy(
            .failed(.execution(.validationFailed(l1)), retry: .packOnly), plan: nil, hasMacros: false)
        guard case .stopped(let stopped) = damaged else { return }
        let l = Localizer(language: language)
        #expect(stopped.reason == l.t(.simpleCopyFailedCheck))
        #expect(stopped.details?.items.first?.title == l.t(.simpleCopyFailedReport))
    }

    // MARK: Frame

    private static func chrome(
        _ step: SimpleStep, finding: SimpleFinding = .optimizable, plan: SimplePlan? = simplePlan(),
        screen: PlanScreen? = planScreen([]), copy: SimpleCopyState? = nil, notice: OptimizeNotice? = nil,
        excel: Bool = true, name: String = "a.xlsx", language: ReportLanguage = .ru
    ) -> SimpleChromeModel {
        SimplePresenter(language: language).chrome(
            SimpleChromeInput(
                step: step, finding: finding, plan: plan, screen: screen, fileName: name, copy: copy, notice: notice,
                isExcelInstalled: excel))
    }

    @Test(arguments: languages)
    func theMainButtonFollowsTheStep(language: ReportLanguage) {
        let l = Localizer(language: language)
        let asked = simplePlan([pack], [question(.rules)])
        let next = Self.chrome(.found, plan: asked, language: language)
        #expect(next.steps == SimpleStep.allCases && next.primary?.action == .next && next.back?.action == .back)
        #expect(
            next.spokenStep == l.t(.simpleStepSpoken, [.integer(2), .integer(4), .literal(l.t(.simpleStepFound))]))
        let short = Self.chrome(.found, language: language)
        #expect(short.steps == [.book, .found, .copy] && short.primary?.action == .save && short.notice == nil)
        #expect(short.safeLine == l.t(.simpleSafe, [.literal("a.xlsx")]))
        let last = Self.chrome(.permissions, plan: asked, language: language)
        #expect(last.primary?.action == .save && last.primary?.isEnabled == true)
        #expect(last.safeLine.hasSuffix(l.t(.simpleSafeWillBe, [.literal(l.byteCount(5_100_000))])))
        #expect(!last.isDone)

        for finding in [SimpleFinding.refused(.addIn), .compact, .noPlan("")] {
            let chrome = Self.chrome(.found, finding: finding, language: language)
            #expect(chrome.primary?.action == .anotherBook && chrome.back == nil)
        }
        #expect(Self.chrome(.found, finding: .loading, plan: nil, screen: nil).primary == nil)
    }

    /// Off only with a reason, and the reason comes before the news.
    @Test func aButtonThatIsOffSaysWhy() {
        let l = Localizer(language: .ru)
        let asked = simplePlan([pack], [question(.rules)])
        let checking = Self.chrome(
            .found, screen: planScreen([], canSave: false, isLocked: true), notice: .writeCancelled)
        #expect(checking.primary?.isEnabled == false && checking.notice == l.t(.optimizeHintChecking))
        let empty = Self.chrome(.permissions, plan: asked, screen: planScreen([], canSave: false))
        #expect(empty.primary?.isEnabled == false && empty.notice == l.t(.simplePermNothingYet))
        // everything is off in the advanced view and there is nothing to tick here, the signature does not count
        for plan in [simplePlan(), simplePlan([pack], [signature])] {
            let stuck = Self.chrome(.found, plan: plan, screen: planScreen([], canSave: false))
            #expect(stuck.primary?.isEnabled == false && stuck.notice == l.t(.simpleFoundNothingSelected))
        }
        // the way to the questions stays open: a tick there may give something to save
        let next = Self.chrome(.found, plan: asked, screen: planScreen([], canSave: false), notice: .writeCancelled)
        #expect(next.primary?.isEnabled == true && next.notice == l.t(.optimizeNoticeWriteCancelled))
    }

    @Test func theFrameOfTheCopy() async throws {
        let l = Localizer(language: .ru)
        let committing = Self.chrome(
            .copy, copy: .writing(WriteProgress(phase: .committing, done: 0, total: 0)))
        #expect(committing.primary == nil && committing.back?.isEnabled == false)
        let writing = Self.chrome(.copy, copy: .writing(WriteProgress(phase: .writing, done: 0, total: 0)))
        #expect(writing.back?.action == .cancelWrite && writing.back?.isEnabled == true)

        let presenter = SimplePresenter(language: .ru)
        let state = try #require(
            presenter.copyState(.result(try await ReportSample.report()), screen: nil, retry: nil))
        let done = Self.chrome(.copy, copy: state)
        #expect(done.isDone && done.back == nil && done.primary?.action == .openInExcel)
        #expect(done.extra.map(\.action) == [.showInFinder, .anotherBook])
        let without = Self.chrome(.copy, copy: state, excel: false)
        #expect(without.primary?.action == .showInFinder && without.extra.map(\.action) == [.anotherBook])

        let place = Self.chrome(.copy, copy: .failed(.targetIsSource, retry: nil))
        #expect(place.primary?.action == .chooseTargetAgain && place.back?.action == .back)
        let changed = Self.chrome(.copy, copy: .failed(.execution(.sourceChanged), retry: nil))
        #expect(changed.primary?.action == .reopen && changed.back == nil)
        #expect(changed.safeLine == l.t(.simpleCopyReadOnly))
    }

    @Test func namesFromTheDiskStayOnOneLine() {
        let chrome = Self.chrome(.found, name: "a\nb\u{202E}.xlsx")
        #expect(!chrome.safeLine.contains("\n") && !chrome.safeLine.contains("\u{202E}"))
    }

    /// The map of the weight knows the macros of any format.
    @Test func macrosAreFoundInTheReport() async throws {
        #expect(SimplePresenter.hasMacros(try await report("RANGE-002/pos_macro_book.xlsm", .en)))
        #expect(!SimplePresenter.hasMacros(try await report("PKG-003/pos_calcchain.xlsx", .en)))
    }
}
