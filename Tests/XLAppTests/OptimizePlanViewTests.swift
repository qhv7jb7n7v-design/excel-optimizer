import AppKit
import SwiftUI
import Testing
import XLCore
import XLReport

@testable import XLApp

// Design 2.7 §8: the plan of the section, from the model to the pixels. `planInput` is the only way the raw state
// of the model reaches the presenter, so what it maps is checked on the real model; the views draw the screens
// of every state in both languages and both themes (`ImageRenderer` draws no scroll view).

private let books = [
    "PKG-003/pos_calcchain.xlsx", "META-001/pos_printer_settings.xlsx", "PKG-001/pos_signed.xlsx",
    "PKG-001/neg_crc_mismatch.xlsx", "F-01/pos_xlam_addin.xlam",
    "F-01/pos_xlsx_backslash_names.xlsx",
]

@MainActor private func source(_ path: String) -> PlanSource {
    PlanSource(name: URL(filePath: path).lastPathComponent, size: 40_000)
}

@MainActor private func expectDrawn(_ view: some View, sourceLocation: SourceLocation = #_sourceLocation) {
    for scheme in [ColorScheme.light, .dark] {
        let image = rendered(view.frame(width: WindowMetrics.minimumWidth), scheme)
        #expect((image?.width ?? 0) > 0 && (image?.height ?? 0) > 0, sourceLocation: sourceLocation)
    }
}

@MainActor @Suite(.serialized) struct OptimizePlanViewTests {
    // MARK: The input of the model

    @Test func aSettledPlanMapsTheModelToTheInput() async throws {
        let (session, found) = await openedSession(AnalysisFixtures.url("PKG-003/pos_calcchain.xlsx"))
        let model = try #require(found)
        await model.settle()
        let input = try #require(model.planInput(source: source("pos_calcchain.xlsx")))

        #expect(input.selection == model.selection && input.status == .exact && input.integrity == .sound)
        #expect(
            input.chosen?.selected == model.estimate?.selected && input.separate == model.separate)
        let screen = try #require(model.planScreen(source: source("pos_calcchain.xlsx"), language: .en))
        #expect(screen.availability == .plan && screen.canSave && screen.total?.status == .exact)
        #expect(planRawKeys(in: screen) == [])
        #expect(model.isPlanActive)
        _ = session
    }

    @Test func aClickMovesTheInputToTheNewSelection() async throws {
        let (session, found) = await openedSession(AnalysisFixtures.url("PKG-003/pos_calcchain.xlsx"))
        let model = try #require(found)
        await model.settle()
        let first = try #require(model.selection.first)
        model.toggle(first)
        let input = try #require(model.planInput(source: source("pos_calcchain.xlsx")))

        #expect(!input.selection.contains(first))
        #expect(input.status == .refining)  // the dry run of the new selection is on its way
        await model.settle()
        _ = session
    }

    @Test func aDamagedSourceLocksThePlanWithAnError() async throws {
        let (session, found) = await openedSession(AnalysisFixtures.url("PKG-001/neg_crc_mismatch.xlsx"))
        let model = try #require(found)
        await model.settle()
        let screen = try #require(model.planScreen(source: source("neg_crc_mismatch.xlsx"), language: .ru))

        #expect(screen.isLocked && !screen.canSave)
        #expect(screen.banners.first?.kind == .error)
        #expect(screen.cards.allSatisfy { !$0.isEnabled })
        _ = session
    }

    @Test(arguments: ["F-01/pos_xlsx_backslash_names.xlsx", "F-01/pos_xlam_addin.xlam"], ReportLanguage.allCases)
    func anUnavailablePhaseBecomesABanner(path: String, language: ReportLanguage) async throws {
        let (session, found) = await openedSession(AnalysisFixtures.url(path))
        let model = try #require(found)
        await model.settle()
        guard case .unavailable = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        let screen = try #require(model.planScreen(source: source(path), language: language))

        guard case .unavailable(let banner) = screen.availability else {
            Issue.record("no banner")
            return
        }
        #expect(!banner.text.isEmpty && screen.cards.isEmpty && !screen.canSave)
        #expect(!model.isPlanActive)
        _ = session
    }

    // MARK: Pixels

    @Test(arguments: books, ReportLanguage.allCases)
    func everyPlanDraws(path: String, language: ReportLanguage) async throws {
        let (session, found) = await openedSession(AnalysisFixtures.url(path))
        let model = try #require(found)
        await model.settle()
        let screen = try #require(model.planScreen(source: source(path), language: language))

        expectDrawn(OptimizePlanView(screen: screen, text: ReportText(language: language)))
        expectDrawn(OptimizePlanView(screen: screen, text: ReportText(language: language), isActive: false))
        _ = session
    }

    @Test(arguments: ReportLanguage.allCases)
    func theSectionDrawsWhileThePlanIsLoadingAndAfter(language: ReportLanguage) async throws {
        let (session, found) = await openedSession(AnalysisFixtures.url("PKG-003/pos_calcchain.xlsx"))
        let model = try #require(found)
        let context = OptimizeContext(model: model, source: source("pos_calcchain.xlsx"))
        let text = ReportText(language: language)

        expectDrawn(OptimizeSection(context: context, text: text))  // maybe still loading
        await model.settle()
        expectDrawn(OptimizeSection(context: context, text: text))
        _ = session
    }

    @Test(arguments: ReportLanguage.allCases)
    func theCardsAreOneElementForVoiceOver(language: ReportLanguage) async throws {
        let (session, found) = await openedSession(AnalysisFixtures.url("META-001/pos_printer_settings.xlsx"))
        let model = try #require(found)
        await model.settle()
        let screen = try #require(model.planScreen(source: source("x.xlsx"), language: language))

        let consent = ReportText(language: language)(.optimizeCardNeedsConsent)
        #expect(!screen.cards.isEmpty)
        for card in screen.cards {
            #expect(card.spoken.contains(card.title))
            #expect(card.riskLabel == (card.risk == .low ? "" : consent))
            #expect(card.riskLabel.isEmpty || card.spoken.contains(card.riskLabel))
            #expect(!card.spokenState.isEmpty)
        }
        let medium = try #require(screen.cards.first { $0.risk == .medium })
        let warning = try #require(medium.warning)
        #expect(!medium.isSelected && medium.spoken.contains(warning))
        _ = session
    }

    // MARK: The operations of 0.3 (design 3.2, section 7, T22)

    /// "Was N, will be M" in words of the language, for everything that is counted.
    @Test(arguments: ReportLanguage.allCases)
    func theCountsOfACardAreInWords(language: ReportLanguage) {
        let text = ReportText(language: language)
        for what in [OptimizationCount.What.rows, .columns, .rules] {
            let lines = OptimizeCard.planned([OptimizationCount(what: what, before: 1_225, after: 7)], text)
            #expect(lines.count == 1 && planRawKeys(in: lines) == [])
            #expect(lines.first?.contains(text.localizer.integer(1_225)) == true && lines.first?.contains("7") == true)
        }
    }

    /// The width of a figure is the same with "≈" and without it.
    @Test(arguments: ["\u{2212}2,9 МБ", "12.4 MB → 9.1 MB"])
    func aFigureKeepsItsWidthWhenItBecomesExact(words: String) throws {
        let rough = words.contains("→") ? "12.4 MB → ≈\u{A0}9.1 MB" : "≈\u{A0}" + words
        let before = try #require(rendered(SteadyFigure(words: rough)))
        let after = try #require(rendered(SteadyFigure(words: words)))
        #expect(abs(before.width - after.width) <= 1 && before.height == after.height)
    }

    /// Every operation there is, on one screen; at both widths, in every state of the figures.
    @Test(arguments: ReportLanguage.allCases)
    func sevenOperationsDraw(language: ReportLanguage) async throws {
        for status in [PlanEstimateStatus.refining, .exact] {
            let screen = try await everything(language, status)
            #expect(screen.cards.count == 7 && Set(screen.cards.map(\.id)).count == 7)
            #expect(screen.risk == .medium && planRawKeys(in: screen) == [])
            let view = OptimizePlanView(screen: screen, text: ReportText(language: language)).padding(24)
            var heights: [Int] = []
            for width in [narrowPage, widePage] {
                for scheme in [ColorScheme.light, .dark] {
                    let image = try #require(rendered(view.frame(width: width), scheme))
                    #expect(image.width == Int(width), "something is wider than the page")
                    heights.append(image.height)
                }
                try snapshot(view, width: width, "plan-\(language.rawValue)-\(status)-\(Int(width))")
            }
            #expect((heights.last ?? 0) <= (heights.first ?? 0))
        }
    }

    /// With every confirmation there is, the sheet is no higher than the smallest window; with one it does not
    /// take the room of six.
    @Test(arguments: ReportLanguage.allCases)
    func theSheetFitsTheSmallestWindow(language: ReportLanguage) throws {
        let new: [WriteConfirmation] = [
            .usedRangeChange, .futureInputFormat, .blankSheetFormats, .conditionalFormatMerge,
        ]
        var heights: [Double] = []
        for required in [[WriteConfirmation.signedPackage], new, WriteConfirmation.allCases] {
            let sheet = OptimizeConfirmSheet(
                presentation: ConfirmationPresenter(language: language).presentation(of: required, sheets: 12),
                text: ReportText(language: language), proceed: { _ in }, cancel: {})
            heights.append(NSHostingView(rootView: sheet).fittingSize.height)
            try snapshot(sheet, width: 480, "sheet-\(language.rawValue)-\(required.count)")
        }
        #expect(heights.allSatisfy { $0 > 100 && $0 <= WindowMetrics.minimumHeight }, "\(heights)")
        #expect(heights[0] < heights[1], "\(heights)")
    }
}

/// The page beside the sidebar in the smallest window, and in one of 900 pt.
private let narrowPage = WindowMetrics.minimumWidth - 190
private let widePage = 900.0 - 190

/// The seven cards of the fixtures on one screen with a long name of the file; no fixture has all of them.
@MainActor private func everything(
    _ language: ReportLanguage, _ status: PlanEstimateStatus
) async throws -> PlanScreen {
    var cards: [PlanCard] = []
    for path in [
        "PKG-003/pos_calcchain.xlsx", "META-001/pos_thumbnail.xlsx", "META-001/pos_printer_settings.xlsx",
        "RANGE-001/pos_macro_book.xlsm", "RANGE-002/pos_macro_book.xlsm", "RANGE-003/pos_fragments.xlsx",
    ] {
        let (_, found) = await openedSession(AnalysisFixtures.url(path))
        let model = try #require(found)
        await model.settle()
        let screen = try #require(model.planScreen(source: source(path), language: language))
        cards += screen.cards.filter { card in !cards.contains { $0.id == card.id } }
    }
    let book = try await PlannedBook("PKG-003/pos_calcchain.xlsx")
    let size: Int64 = 12_400_000
    let selection = book.proposal.defaultSelection
    let name = "Сводный бюджет подразделений и филиалов на 2027 год, согласованная версия 14 (копия).xlsx"
    let rough = status != .exact
    let base = PlanPresenter(language: language).screen(
        PlanInput(
            proposal: book.proposal, source: PlanSource(name: name, size: size), selection: selection, status: status,
            chosen: rough
                ? nil : try SavingsEstimateSample.make(selected: selection, sourceSize: size, resultSize: 9_100_000),
            selected: PlanAmount(bytes: 7_400_000, isApproximate: rough),
            gross: PlanAmount(bytes: 8_100_000, isApproximate: rough),
            heuristic: book.proposal.heuristic, integrity: .sound))
    #expect(rough || base.total?.sharedNote != nil)
    let localizer = PlanPresenter(language: language).localizer
    return PlanScreen(
        availability: .plan, sourceLine: base.sourceLine, banners: [],
        signedNote: localizer.string(UIKey.optimizeSignedNote.rawValue),
        cards: cards.sorted { $0.risk < $1.risk }, notOffered: base.notOffered, notDone: base.notDone,
        total: base.total, risk: .medium,
        riskText: localizer.t(.optimizeSelectionConsent),
        isLocked: false, canSave: true, saveHint: nil)
}

/// With XLOPT_PLAN_SNAPSHOTS=<folder>: the view with real AppKit controls, in both themes, to be looked at.
@MainActor private func snapshot(_ view: some View, width: CGFloat, _ name: String) throws {
    guard let folder = ProcessInfo.processInfo.environment["XLOPT_PLAN_SNAPSHOTS"] else { return }
    for (theme, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
        let host = NSHostingView(rootView: view.frame(width: width).background(Color(.windowBackgroundColor)))
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
        let picture = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: picture)
        let data = try #require(picture.representation(using: .png, properties: [:]))
        try data.write(to: URL(filePath: folder).appending(path: "\(name)-\(theme).png"))
    }
}
