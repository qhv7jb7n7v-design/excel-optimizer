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
            input.chosen?.selected == model.estimate?.selected && input.full?.selected == model.fullEstimate?.selected)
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

        #expect(!screen.cards.isEmpty)
        for card in screen.cards {
            #expect(card.spoken.contains(card.title) && card.spoken.contains(card.riskLabel))
            #expect(!card.spokenState.isEmpty)
        }
        let medium = try #require(screen.cards.first { $0.risk == .medium })
        let warning = try #require(medium.warning)
        #expect(!medium.isSelected && medium.spoken.contains(warning))
        _ = session
    }
}
