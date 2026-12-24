import Foundation
import Testing
import XLReport

@testable import XLApp

/// What VoiceOver is told on the screens of 0.5. There is no accessibility tree in a render, so the words that
/// the views hand to VoiceOver are checked here.
@MainActor @Suite(.serialized) struct SpokenTests {
    /// The cards of the styles are counted in things, and what stands under the figure is heard too.
    @Test(arguments: ReportLanguage.allCases)
    func aCardOfStylesSaysWhatIsUnderItsFigure(language: ReportLanguage) async throws {
        let (session, found) = await openedSession(AnalysisFixtures.url("STYLE-003/pos_basic.xlsx"))
        let model = try #require(found)
        await model.settle()
        let screen = try #require(
            model.planScreen(source: PlanSource(name: "a.xlsx", size: 40_000), language: language))
        let card = try #require(screen.cards.first { $0.code == "STYLE-003" })
        try #require(!card.notes.isEmpty && !card.counts.isEmpty)
        let text = ReportText(language: language)
        let spoken = OptimizeSpeech.card(card, counts: OptimizeCard.planned(card.counts, text), text: text)
        for note in card.notes { #expect(spoken.contains(note), "\(spoken)") }
        _ = session
    }

    @Test(arguments: ReportLanguage.allCases)
    func aProblemSaysHowSeriousItIsAndAListItsColumns(language: ReportLanguage) async throws {
        let (session, _) = await openedSession(AnalysisFixtures.url("A-02/pos_sheet_states.xlsx"))
        guard case .report(let result) = session.state else { throw ExportError.noReport }
        let screen = ReportPresenter(language: language).screen(result)
        let text = ReportText(language: language)
        let row = try #require(screen.problems.first?.rows.first)
        let spoken = ProblemRow.spoken(row, text: text)
        #expect(spoken.hasPrefix(text(row.finding.severity.spokenKey) + ". "))
        #expect(spoken.hasSuffix(row.finding.message))

        let (other, _) = await openedSession(AnalysisFixtures.url("A-04/pos_cellxf_unused.xlsx"))
        guard case .report(let counted) = other.state else { throw ExportError.noReport }
        let styles = try #require(ReportPresenter(language: language).screen(counted).styles?.content)
        let list = try #require(styles.lists.first)
        let line = StyleListGrid.spoken(list, text: text)
        for words in [list.name, list.total, list.unused, list.duplicates, text.shared("md.column.unused")] {
            #expect(line.contains(words))
        }
    }
}
