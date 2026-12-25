import Foundation
import SwiftUI
import Testing

@testable import XLApp
@testable import XLCore
@testable import XLReport

/// "The workbook may not open in Excel", said once more before a copy is saved (cards A-08 and GSHEET-001).
@MainActor @Suite(.serialized) struct OpeningNoticeTests {
    @Test(
        arguments: [
            "GSHEET-001/pos_wont_open.xlsx", "GSHEET-001/pos_half_prefixed.xlsx",
            "GSHEET-001/pos_wont_open_places.xlsx",
            "A-08/pos_lost_column.xlsx", "A-08/pos_lost_in_names.xlsx",
        ])
    func aNoticeAloneStillOpensTheSheet(fixture: String) async throws {
        let (session, found) = await openedSession(AnalysisFixtures.url(fixture))
        let model = try #require(found)
        await model.settle()
        let warning = try #require(model.openingWarning(language: .en))
        #expect(!warning.reasons.isEmpty)

        model.requestSave()
        guard case .confirming(let required) = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        #expect(required.isEmpty)

        model.backToPlan()  // Cancel
        guard case .plan = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }

        model.requestSave()
        model.confirm([])  // "Continue…": nothing to tick
        guard case .choosingTarget = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        _ = session
    }

    @Test(
        arguments: [
            "GSHEET-001/pos_frozen.xlsx", "GSHEET-001/pos_rule.xlsx", "A-08/pos_chart_lost_link.xlsx",
            "A-08/pos_broken_name.xlsx",
        ])
    func withoutANoticeAndConfirmationsThereIsNoSheet(fixture: String) async throws {
        let (session, found) = await openedSession(AnalysisFixtures.url(fixture))
        let model = try #require(found)
        await model.settle()
        #expect(model.openingWarning(language: .en) == nil)

        model.requestSave()
        guard case .choosingTarget = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        _ = session
    }

    @Test(arguments: ReportLanguage.allCases)
    func theSheetCarriesTheNoticeWithTheConfirmations(language: ReportLanguage) async throws {
        let (session, found) = await openedSession(AnalysisFixtures.url("GSHEET-001/pos_wont_open.xlsx"))
        let model = try #require(found)
        await model.settle()
        let warning = try #require(model.openingWarning(language: language))
        let presentation = ConfirmationPresenter(language: language).presentation(
            of: [.printerSettingsReset], sheets: 1, opening: warning)
        #expect(presentation.opening == warning)
        #expect(presentation.items.map(\.confirmation) == [.printerSettingsReset])
        #expect(!presentation.isComplete(granted: []))  // the notice does not tick anything for the user

        for items in [
            presentation, ConfirmationPresenter(language: language).presentation(of: [], sheets: 0, opening: warning),
        ] {
            let sheet = OptimizeConfirmSheet(
                presentation: items, text: ReportText(language: language), proceed: { _ in }, cancel: {})
            #expect(rendered(sheet) != nil)
        }
        _ = session
    }

    @Test(arguments: ReportLanguage.allCases)
    func theModulesHaveNamesAndNotCodes(language: ReportLanguage) async throws {
        let text = IntakeText(localizer: Localizer(language: language))
        for code in ["A-01", "A-02", "A-03", "A-04", "A-05", "A-06", "A-07", "A-08", "A-09", "GSHEET-001"] {
            let line = text.stage(.module(ModuleID(rawValue: code), number: 1, total: 10))
            #expect(!line.contains(code), "\(line)")
        }
        let (session, _) = await openedSession(AnalysisFixtures.url("GSHEET-001/pos_wont_open.xlsx"))
        guard case .report(let result) = session.state else { throw ExportError.noReport }
        let screen = ReportPresenter(language: language).screen(result)
        let modules = screen.findingGroups.flatMap(\.rows).map(\.module)
        #expect(modules.contains(language == .ru ? "Книга из Google Sheets" : "Workbook from Google Sheets"))
        #expect(!modules.contains("GSHEET-001") && !modules.contains("A-08"))
        #expect(screen.problems.first?.topic == .opening)
    }
}
