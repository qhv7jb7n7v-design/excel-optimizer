import AppKit
import Foundation
import SwiftUI
import Testing
import XLCore
import XLModules
import XLReport

@testable import XLApp

// Design 3.2 §9, T25: the screens of 0.3 in both languages, both themes and both contrasts, at the narrowest page
// and at the page of a 900 pt window; and the words VoiceOver gets there. A hidden window gives no accessibility
// tree and no controls, so the stops and the keyboard are checked by hand.
//
// With XLOPT_PLAN_SNAPSHOTS=<folder> every picture is written there, to be looked at.

/// The page beside the sidebar in the smallest window, and in one of 900 pt.
private let pages: [Double] = [WindowMetrics.minimumWidth - 190, 900 - 190]

private let appearances: [(name: String, value: NSAppearance.Name)] = [
    ("light", .aqua), ("dark", .darkAqua), ("light-contrast", .accessibilityHighContrastAqua),
    ("dark-contrast", .accessibilityHighContrastDarkAqua),
]

/// The view as AppKit draws it, with its real controls.
@MainActor private func picture(_ view: some View, width: Double, _ appearance: NSAppearance.Name) -> NSBitmapImageRep?
{
    autoreleasepool {
        let host = NSHostingView(rootView: view.frame(width: width).background(Color(.windowBackgroundColor)))
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        guard let picture = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
        host.cacheDisplay(in: host.bounds, to: picture)
        return picture
    }
}

/// Draws in every appearance at both widths; nothing may ask for more width than the page has.
@MainActor private func expectDrawn(
    _ view: some View, _ name: String, widths: [Double] = pages, sourceLocation: SourceLocation = #_sourceLocation
) throws {
    for width in widths {
        let image = try #require(rendered(view.frame(width: width)), sourceLocation: sourceLocation)
        #expect(image.width == Int(width), "\(name): wider than the page", sourceLocation: sourceLocation)
        var looks: [Data] = []
        for appearance in appearances {
            let drawn = try #require(
                picture(view, width: width, appearance.value), "\(name) \(appearance.name)",
                sourceLocation: sourceLocation)
            // AppKit counts in pixels of the screen: the width of the page, once or twice
            #expect(drawn.pixelsWide % Int(width) == 0, "\(name) \(appearance.name)", sourceLocation: sourceLocation)
            let data = try #require(drawn.representation(using: .png, properties: [:]))
            looks.append(data)
            if let folder = ProcessInfo.processInfo.environment["XLOPT_PLAN_SNAPSHOTS"] {
                try data.write(
                    to: URL(filePath: folder).appending(path: "\(name)-\(Int(width))-\(appearance.name).png"))
            }
        }
        #expect(looks[0] != looks[1], "\(name): the theme changes nothing", sourceLocation: sourceLocation)
    }
}

private let range2 = opportunityID("RANGE-002")

/// The result of a real write of a book with RANGE-002, and the plan it was made from.
@MainActor private func written(
    _ language: ReportLanguage
) async throws -> (report: ExecutionReport, plan: PlanScreen) {
    let folder = try Workfolder()
    defer { folder.remove() }
    let (_, found) = await openedSession(try folder.copy("RANGE-002/pos_row_style.xlsx"))
    let model = try #require(found)
    await model.settle()
    model.toggle(range2)
    await model.settle()
    let plan = try #require(
        model.planScreen(source: PlanSource(name: "pos_row_style.xlsx", size: 40_000), language: language))
    model.requestSave()
    model.confirm([.futureInputFormat])
    model.save(to: folder.url.appending(path: "copy.xlsx"))
    await model.writeTask?.value
    guard case .result(let report) = model.phase else { throw PlannedBookError.noPackage("no result") }
    return (report, plan)
}

/// The report with other figures: `ExecutionReport` is `Codable`.
private func altered(_ report: ExecutionReport, _ change: (inout [String: Any]) -> Void) throws -> ExecutionReport {
    var object = try #require(
        JSONSerialization.jsonObject(with: try JSONEncoder().encode(report)) as? [String: Any])
    change(&object)
    return try JSONDecoder().decode(ExecutionReport.self, from: JSONSerialization.data(withJSONObject: object))
}

/// A dry run of a tidy operation that makes the file longer: it "applies".
private func grown(_ selection: Set<OpportunityID>, from source: Int64, to result: Int64) throws -> SavingsEstimate {
    var object = try #require(
        JSONSerialization.jsonObject(
            with: try JSONEncoder().encode(
                SavingsEstimateSample.make(selected: selection, sourceSize: source, resultSize: result)))
            as? [String: Any])
    var savings = object["savings"] as? [[String: Any]] ?? []
    for index in savings.indices { savings[index]["verdict"] = SavingVerdict.applies.rawValue }
    object["savings"] = savings
    return try JSONDecoder().decode(SavingsEstimate.self, from: JSONSerialization.data(withJSONObject: object))
}

/// The three states of the comparison of the sheets, on a copy that grew.
private func states(of report: ExecutionReport) throws -> [(name: String, report: ExecutionReport)] {
    let grown = try altered(report) { object in
        object["resultSize"] = report.sourceSize + 1_234
        var savings = object["savings"] as? [[String: Any]] ?? []
        for index in savings.indices { savings[index]["bytes"] = -411 }
        object["savings"] = savings
        object["overhead"] = -1
    }
    let failed = try altered(grown) { object in
        object["l2"] = [
            "sheetsChecked": 1, "differenceCount": 1,
            "differences": [["part": "/xl/worksheets/sheet1.xml", "check": "content", "row": 3]],
        ]
    }
    let notNeeded = try altered(grown) { $0["l2"] = nil }
    return [("same", grown), ("differs", failed), ("nothingToCompare", notNeeded)]
}

@MainActor private func resultView(_ screen: ResultScreen, _ language: ReportLanguage) -> some View {
    let text = ReportText(language: language)
    return OptimizeResultView(
        screen: screen, showInFinder: {}, toPlan: {}, toPlanLabel: text(.optimizeResultToPlan),
        finderLabel: text(.optimizeResultFinder)
    )
    .environment(
        \.optimizationExport,
        OptimizationExport(localizer: Localizer(language: language), action: ReportExportAction { _ in }))
}

private let noData = opportunityID("RANGE-001.noData")

/// The plan and the confirmations of a blank form in a book with macros: without the clearing and with it, and the
/// result of the write with it.
@MainActor private func form(
    _ language: ReportLanguage
) async throws -> (left: PlanScreen, taken: PlanScreen, asked: [WriteConfirmation], report: ExecutionReport) {
    let folder = try Workfolder()
    defer { folder.remove() }
    let (_, found) = await openedSession(try folder.copy("RANGE-001/pos_form_macros.xlsm"))
    let model = try #require(found)
    await model.settle()
    let source = PlanSource(name: "pos_form_macros.xlsm", size: 40_000)
    let left = try #require(model.planScreen(source: source, language: language))
    model.toggle(noData)
    await model.settle()
    let taken = try #require(model.planScreen(source: source, language: language))
    model.requestSave()
    guard case .confirming(let asked) = model.phase else { throw PlannedBookError.noPackage("nothing asked") }
    model.confirm(Set(asked))
    model.save(to: folder.url.appending(path: "copy.xlsm"))
    await model.writeTask?.value
    guard case .result(let report) = model.phase else { throw PlannedBookError.noPackage("no result") }
    return (left, taken, asked, report)
}

/// The same plan as if five sheets had no data, one of them with the longest name Excel allows.
@MainActor private func fiveSheets(_ screen: PlanScreen, _ language: ReportLanguage) -> PlanScreen {
    let names = ["Бланк заявки на поставку 2026г.", "Акт сверки", "Заявка", "Накладная", "Пропуск"]
    let cards = screen.cards.map { card in
        guard card.id == noData else { return card }
        var card = card
        card.sheets = PlanPresenter(language: language).sheetLine(names)
        card.allSheets = names
        return card
    }
    return PlanScreen(
        availability: screen.availability, sourceLine: screen.sourceLine, banners: screen.banners,
        signedNote: screen.signedNote, cards: cards, notOffered: screen.notOffered, notDone: screen.notDone,
        total: screen.total, risk: screen.risk, riskText: screen.riskText, isLocked: screen.isLocked,
        canSave: screen.canSave, saveHint: screen.saveHint)
}

@MainActor @Suite(.serialized) struct RenderOptimizeRangesTests {
    /// The clearing of sheets without data: left and taken, one sheet and five, the sheet of confirmations with the
    /// used range of a book with macros, and the result.
    @Test(arguments: ReportLanguage.allCases)
    func theSheetsWithoutData(language: ReportLanguage) async throws {
        let done = try await form(language)
        let text = ReportText(language: language)
        #expect(done.asked == [.blankSheetFormats, .usedRangeChange])
        for (name, screen) in [("left", done.left), ("taken", done.taken)] {
            for (count, shown) in [("one", screen), ("five", fiveSheets(screen, language))] {
                let card = try #require(shown.cards.first { $0.id == noData })
                #expect(card.isSelected == (name == "taken") && card.sheets != nil && card.warning != nil)
                #expect(planRawKeys(in: shown) == [])
                try expectDrawn(
                    OptimizePlanView(screen: shown, text: text).padding(24),
                    "nodata-plan-\(name)-\(count)-\(language.rawValue)")
            }
        }
        let five = try #require(fiveSheets(done.taken, language).cards.first { $0.id == noData })
        let hint = OptimizeSpeech.hint(five, text: text)
        #expect(five.allSheets.allSatisfy { hint.contains($0) })

        let sheet = OptimizeConfirmSheet(
            presentation: ConfirmationPresenter(language: language).presentation(of: done.asked, sheets: 1),
            text: text, proceed: { _ in }, cancel: {})
        #expect(NSHostingView(rootView: sheet).fittingSize.height <= WindowMetrics.minimumHeight)
        for appearance in appearances {
            let drawn = try #require(picture(sheet, width: 480, appearance.value), "\(appearance.name)")
            if let folder = ProcessInfo.processInfo.environment["XLOPT_PLAN_SNAPSHOTS"] {
                try #require(drawn.representation(using: .png, properties: [:])).write(
                    to: URL(filePath: folder)
                        .appending(path: "nodata-sheet-\(language.rawValue)-\(appearance.name).png"))
            }
        }

        let presenter = ResultPresenter(language: language)
        for (count, plan) in [("one", done.taken), ("five", fiveSheets(done.taken, language))] {
            let screen = presenter.screen(done.report, outcome: .saved, plan: plan)
            #expect(screen.rows.first { $0.id == noData.rawValue }?.detail != nil)
            #expect(planRawKeys(in: screen) == [])
            try expectDrawn(resultView(screen, language), "nodata-result-\(count)-\(language.rawValue)")
        }
    }

    /// Three states, three signs and three texts: told apart without colour. The file that grew shows a plus.
    @Test(arguments: ReportLanguage.allCases)
    func theResultScreen(language: ReportLanguage) async throws {
        let done = try await written(language)
        let presenter = ResultPresenter(language: language)
        var words: Set<String> = []
        var symbols: Set<String> = []
        for state in try states(of: done.report) {
            let screen = presenter.screen(state.report, outcome: .saved, plan: done.plan)
            #expect(screen.savedText.hasPrefix("+") && screen.rows.allSatisfy { $0.text.hasPrefix("+") })
            #expect(screen.rows.contains { $0.detail != nil })
            #expect(planRawKeys(in: screen) == [])
            words.insert(screen.semantics)
            symbols.insert(OptimizeResultView.symbol(of: screen.semanticsPassed))
            // on the narrow page long words wrap, they are not cut: the screen gets taller
            let heights = try pages.map {
                try #require(rendered(resultView(screen, language).frame(width: $0))).height
            }
            #expect(language != .ru || heights[0] > heights[1], "\(heights)")
            try expectDrawn(resultView(screen, language), "result-\(state.name)-\(language.rawValue)")
        }
        #expect(words.count == 3 && symbols.count == 3)
    }

    /// A card that makes the file larger says so in words; its one stop says each thing once.
    @Test(arguments: ReportLanguage.allCases)
    func aCardThatMakesTheFileGrow(language: ReportLanguage) async throws {
        let book = try await PlannedBook("RANGE-002/pos_row_style.xlsx", optimizers: ModuleCatalog.optimizers03)
        let selection: Set<OpportunityID> = [range2]
        let counts = [range2: [OptimizationCount(what: .rows, before: 1_225, after: 7)]]
        let screen = PlanPresenter(language: language).screen(
            PlanInput(
                proposal: book.proposal, source: PlanSource(name: "book.xlsx", size: 40_000), selection: selection,
                status: .exact,
                chosen: try grown(selection, from: 40_000, to: 41_200),
                heuristic: book.proposal.heuristic, integrity: .sound, counts: counts))
        let card = try #require(screen.cards.first { $0.id == range2 })
        let text = ReportText(language: language)
        #expect(card.detail?.contains(language == .ru ? "вырастет" : "grows") == true, "\(card.detail ?? "-")")
        #expect(screen.canSave && screen.saveHint == nil)

        let planned = OptimizeCard.planned(card.counts, text)
        let label = OptimizeSpeech.card(card, counts: planned, text: text)
        #expect(label.contains(card.title) && label.contains(card.riskLabel))
        #expect(label.contains(planned[0]) && label.contains(card.detail ?? "-"))
        #expect(label.components(separatedBy: card.title).count == 2)
        // the short figure gives way to "was N, will be M"
        #expect(!label.contains(card.figure.text), "\(label)")
        let warning = OptimizeSpeech.plain(try #require(card.warning))
        #expect(label.components(separatedBy: warning).count == 2, "\(label)")
        #expect(!label.contains("⚠") && !card.spokenState.isEmpty && !label.contains(card.spokenState + ","))
        let hint = OptimizeSpeech.hint(card, text: text)
        #expect(hint.contains("RANGE-002") && !hint.contains(planned[0]))

        try expectDrawn(OptimizePlanView(screen: screen, text: text).padding(24), "plan-grows-\(language.rawValue)")
    }

    /// Without the counts of the analysis the card says its own figure.
    @Test(arguments: ReportLanguage.allCases)
    func aCardWithoutCountsSaysItsFigure(language: ReportLanguage) async throws {
        let book = try await PlannedBook("RANGE-003/pos_fragments.xlsx", optimizers: ModuleCatalog.optimizers03)
        let screen = PlanPresenter(language: language).screen(await book.input())
        let card = try #require(screen.cards.first { $0.id == opportunityID("RANGE-003") })
        let label = OptimizeSpeech.card(card, counts: [], text: ReportText(language: language))
        #expect(label.contains(card.figure.spoken) && label.contains(card.title))
    }

    /// Signs that are read by their names do not reach the voice; a guess is said in a word.
    @Test(arguments: ReportLanguage.allCases)
    func theWordsOfTheTotal(language: ReportLanguage) {
        let text = ReportText(language: language)
        #expect(OptimizeSpeech.plain("12,4 МБ → ≈\u{A0}9,1 МБ ✓ точно") == "12,4 МБ, 9,1 МБ точно")
        let alone = OptimizeSpeech.alone("x: ≈\u{A0}\u{2212}2 MB", text: text)
        #expect(alone == "x: " + text(.optimizeStatusRough) + " \u{2212}2 MB")
    }

    /// The two figures under the total keep their place while they are computed, and "≈" turning exact moves
    /// nothing.
    @Test(arguments: ReportLanguage.allCases)
    func theLinesOfTheTotalDoNotMove(language: ReportLanguage) async throws {
        let book = try await PlannedBook("PKG-003/pos_calcchain.xlsx")
        let selection = book.proposal.defaultSelection
        let estimate = try SavingsEstimateSample.make(selected: selection, sourceSize: 40_000, resultSize: 30_000)
        let text = ReportText(language: language)
        var heights: [Int] = []
        for (status, selected, gross) in [
            (PlanEstimateStatus.refining, PlanAmount?.none, PlanAmount?.none),
            (.refining, nil, PlanAmount(bytes: 9_000, isApproximate: true)),
            (.exact, PlanAmount(bytes: 9_000, isApproximate: false), PlanAmount(bytes: 9_000, isApproximate: false)),
        ] {
            let screen = PlanPresenter(language: language).screen(
                PlanInput(
                    proposal: book.proposal, source: PlanSource(name: "book.xlsx", size: 40_000),
                    selection: selection, status: status, chosen: status == .exact ? estimate : nil,
                    selected: selected, gross: gross, heuristic: book.proposal.heuristic, integrity: .sound))
            let total = try #require(screen.total)
            #expect(total.sharedNote == nil && total.overheadText == nil)
            let image = try #require(rendered(OptimizeTotal(total: total, text: text).frame(width: pages[0])))
            heights.append(image.height)
        }
        #expect(Set(heights).count == 1, "\(heights)")
    }

    /// "Not offered, and why", opened, with a sheet of a long name: the reasons wrap and nothing runs out.
    @Test(arguments: ReportLanguage.allCases)
    func theReasonsOfWhatIsNotOffered(language: ReportLanguage) async throws {
        let (_, found) = await openedSession(AnalysisFixtures.url("RANGE-001/neg_cell_indirect.xlsx"))
        let model = try #require(found)
        await model.settle()
        let screen = try #require(
            model.planScreen(source: PlanSource(name: "book.xlsx", size: 40_000), language: language))
        #expect(!screen.notDone.isEmpty && planRawKeys(in: screen) == [])
        let text = ReportText(language: language)
        let title = text.localizer.string(
            UIKey.optimizeNotDoneTitle.rawValue, [.integer(Int64(screen.notDone.count))])
        let opened = OptimizeNotes(title: title, notes: screen.notDone, text: text, isExpanded: true)
        let folded = OptimizeNotes(title: title, notes: screen.notDone, text: text)
        let heights = try [folded, opened].map { try #require(rendered($0.frame(width: pages[0]))).height }
        #expect(heights[1] > heights[0], "\(heights)")
        try expectDrawn(opened.padding(24), "reasons-\(language.rawValue)")
    }

    /// A damaged source: the banner, the cards locked, no button to press.
    @Test(arguments: ReportLanguage.allCases)
    func aDamagedSource(language: ReportLanguage) async throws {
        let book = try await PlannedBook("PKG-003/pos_calcchain.xlsx")
        let screen = PlanPresenter(language: language).screen(
            await book.input(integrity: .damaged([PartName(rawValue: "/xl/worksheets/sheet1.xml")])))
        #expect(screen.isLocked && !screen.canSave && screen.cards.allSatisfy { !$0.isEnabled })
        #expect(screen.banners.contains { $0.kind == .error })
        try expectDrawn(
            OptimizePlanView(screen: screen, text: ReportText(language: language)).padding(24),
            "damaged-\(language.rawValue)")
    }

    /// Seven confirmations, as high as the smallest window allows, in every appearance.
    @Test(arguments: ReportLanguage.allCases)
    func theSheetWithSevenConfirmations(language: ReportLanguage) throws {
        let presentation = ConfirmationPresenter(language: language).presentation(
            of: WriteConfirmation.allCases, sheets: 12)
        #expect(presentation.items.count == 7)
        let sheet = OptimizeConfirmSheet(
            presentation: presentation, text: ReportText(language: language), proceed: { _ in }, cancel: {})
        #expect(NSHostingView(rootView: sheet).fittingSize.height <= WindowMetrics.minimumHeight)
        for appearance in appearances {
            let drawn = try #require(picture(sheet, width: 480, appearance.value), "\(appearance.name)")
            #expect(drawn.size.height <= WindowMetrics.minimumHeight)
            if let folder = ProcessInfo.processInfo.environment["XLOPT_PLAN_SNAPSHOTS"] {
                try #require(drawn.representation(using: .png, properties: [:])).write(
                    to: URL(filePath: folder).appending(path: "sheet-\(language.rawValue)-\(appearance.name).png"))
            }
        }
    }
}
