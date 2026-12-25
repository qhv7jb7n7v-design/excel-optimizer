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
    saves: Int64? = nil, fixes: Bool = false, count: Int = 0, links: Int = 0
) -> SimpleQuestion {
    SimpleQuestion(
        id: kind == .fromAdvanced ? "adv.\(ids.first?.rawValue ?? "")" : "\(kind)", kind: kind, opportunities: ids,
        grants: grants, savedBytes: saves, isRequired: kind == .signature, fixesOpening: fixes, count: count,
        links: links)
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

    @Test(arguments: languages)
    func theWarningIsLastAndSaysWhetherTheNextStepHelps(language: ReportLanguage) async throws {
        let l = Localizer(language: language)
        let presenter = SimplePresenter(language: language)
        let report = try await report("NAME-001/pos_ref_error.xlsx", language)
        let opening = ReportProblemTopic(topic: .opening, title: "", rows: report.problems.first?.rows ?? [])
        let book = ReportScreen(
            verdict: report.verdict, file: report.file, sections: [], errorCount: 0, warningCount: 0, noteCount: 0,
            findingsSummary: "", findingGroups: [], problems: [opening], noteGroups: [], heaviest: [],
            weightMap: nil, structure: nil, images: nil, styles: nil)
        for fixes in [true, false] {
            let screen = presenter.found(
                .optimizable, plan: simplePlan([pack], [question(.names, fixes: fixes, count: 1)]),
                screen: planScreen([card(pack, bytes: 1, language)]), report: book, hasMacros: true)
            #expect(screen.lines.count == SimpleFoundScreen.lineLimit)
            #expect(screen.lines.last?.kind == .warning)
            let key: UIKey = fixes ? .simpleFoundMayNotOpenFixable : .simpleFoundMayNotOpenAsIs
            #expect(screen.lines.last?.text == l.t(key))
        }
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
            case (.futureFormat, .futureInputFormat): .simpleQFormatText
            case (.futureFormat, .usedRangeChange): .simpleQFormatMacros
            case (.rules, .conditionalFormatMerge): .simpleQRulesText
            case (.printer, .printerSettingsReset): .simpleQPrinterText
            case (.macros, .usedRangeChange), (.macros, .macrosMayUseStyleNames): .simpleQMacrosText
            default: nil
            }
        }
        let kinds: [SimpleQuestion.Kind] = [
            .signature, .names, .futureFormat, .rules, .printer, .macros, .fromAdvanced,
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

    /// The card of the names knows of the macros: read, or not.
    @Test(arguments: [
        ("NAME-001/neg_vba_names.xlsm", false), ("NAME-001/neg_vba_unreadable_used.xlsm", true),
    ])
    func theQuestionAboutNamesSaysWhatMacrosHide(fixture: String, isUnreadable: Bool) async throws {
        let l = Localizer(language: .ru)
        let book = try await PlannedBook(fixture, optimizers: ModuleCatalog.optimizers05)
        let screen = PlanPresenter(language: .ru).screen(await book.input())
        try #require(screen.cards.contains { $0.id == NameCardID.card })
        let text = SimplePresenter(language: .ru).consequence(
            question(.names, grants: [.definedNameRemoval], count: 1), screen: screen, hasMacros: false)
        let unreadable = l.string("finding.NAME-001.vbaUnreadable")
        #expect(text.hasSuffix(isUnreadable ? unreadable : l.t(.simpleQNamesMacros)))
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
