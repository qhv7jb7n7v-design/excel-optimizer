import Foundation
import Testing
import XLCore
import XLModules
import XLReport

@testable import XLApp

// The plan and the report of the three operations of 0.3 (design 3.2, section 7, T21), on the real optimizers.

private let range1 = opportunityID("RANGE-001")
private let range2 = opportunityID("RANGE-002")
private let range3 = opportunityID("RANGE-003")

/// A settled model of a fixture, with the screen of its plan.
@MainActor private func plan(
    _ path: String, _ language: ReportLanguage
) async throws -> (model: OptimizationModel, screen: PlanScreen) {
    let (_, found) = await openedSession(AnalysisFixtures.url(path))
    let model = try #require(found)
    await model.settle()
    let source = PlanSource(name: URL(filePath: path).lastPathComponent, size: 40_000)
    return (model, try #require(model.planScreen(source: source, language: language)))
}

@MainActor private func screen(_ model: OptimizationModel, _ language: ReportLanguage) throws -> PlanScreen {
    try #require(model.planScreen(source: PlanSource(name: "book.xlsx", size: 40_000), language: language))
}

@MainActor
@Suite(.serialized) struct RangePlanTests {
    /// RANGE-001 is ticked in .xlsx and asks for nothing; in .xlsm it is not and asks about the used range.
    @Test func cellsPastTheData() async throws {
        let plain = try await plan("RANGE-001/pos_tail_columns.xlsx", .en)
        let card = try #require(plain.screen.cards.first { $0.id == range1 })
        #expect(card.isSelected && card.risk == .low && card.warning == nil)
        #expect(card.detail?.hasPrefix("cells: ") == true, "\(card.detail ?? "-")")
        #expect(!plain.model.requiredConfirmations.contains(.usedRangeChange))

        let macros = try await plan("RANGE-001/pos_macro_book.xlsm", .ru)
        let medium = try #require(macros.screen.cards.first { $0.id == range1 })
        #expect(!medium.isSelected && medium.risk == .medium && medium.warning != nil)
        macros.model.toggle(range1)
        await macros.model.settle()
        #expect(macros.model.requiredConfirmations.contains(.usedRangeChange))
        let chosen = try screen(macros.model, .ru)
        #expect(
            chosen.risk == .medium && chosen.riskText == "Риск выбранного: средний риск", "\(chosen.riskText ?? "-")")
        #expect(planRawKeys(in: chosen) == [])
    }

    @Test(arguments: ReportLanguage.allCases)
    func formatsOfRowsAreCountedInThings(language: ReportLanguage) async throws {
        let found = try await plan("RANGE-002/pos_row_style.xlsx", language)
        let card = try #require(found.screen.cards.first { $0.id == range2 })
        #expect(!card.isSelected && card.risk == .medium)
        #expect(card.figure.text == (language == .ru ? "строк: 4" : "rows: 4"), "\(card.figure.text)")
        #expect(card.counts == [OptimizationCount(what: .rows, before: 4, after: 0)])
        #expect(card.detail != nil)
        found.model.toggle(range2)
        await found.model.settle()
        #expect(found.model.requiredConfirmations == [.futureInputFormat])
        #expect(planRawKeys(in: try screen(found.model, language)) == [])
    }

    @Test(arguments: ReportLanguage.allCases)
    func equalRulesAreCountedBeforeAndAfter(language: ReportLanguage) async throws {
        let found = try await plan("RANGE-003/pos_fragments.xlsx", language)
        let card = try #require(found.screen.cards.first { $0.id == range3 })
        let count = try #require(card.counts.first)
        #expect(count.what == .rules && count.before > count.after)
        #expect(card.figure.text.contains("\(count.before) → \(count.after)"), "\(card.figure.text)")
        // a tidy operation is never "not offered", whatever it does to the size
        #expect(!found.model.notOffered.contains(range3))
        found.model.toggle(range3)
        await found.model.settle()
        #expect(found.model.requiredConfirmations == [.conditionalFormatMerge])
        #expect(found.model.canSave)
        #expect(planRawKeys(in: try screen(found.model, language)) == [])
    }

    /// Gross and Selected come with the figures; the sheet of confirmations is one for everything selected.
    @Test func theThreeFiguresAndOneSheet() async throws {
        let (model, _) = try await plan("RANGE-002/pos_row_style.xlsx", .en)
        model.toggle(range2)
        await model.settle()
        let shown = try screen(model, .en)
        let total = try #require(shown.total)
        #expect(total.status == .exact && total.grossText != nil && total.selectedText != nil)
        #expect(model.gross?.isApproximate == false && model.selected?.isApproximate == false)
        model.requestSave()
        guard case .confirming(let asked) = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        #expect(asked == [.futureInputFormat])
    }

    /// The report says in words what L2 did and what the tidy operation took away.
    @Test(arguments: ReportLanguage.allCases)
    func theReportAfterTheWrite(language: ReportLanguage) async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let file = try folder.copy("RANGE-002/pos_row_style.xlsx")
        let (_, found) = await openedSession(file)
        let model = try #require(found)
        await model.settle()
        model.toggle(range2)
        await model.settle()
        let plan = try screen(model, language)
        model.requestSave()
        model.confirm([.futureInputFormat])
        model.save(to: folder.url.appending(path: "copy.xlsx"))
        await model.writeTask?.value
        guard case .result(let report) = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        let presenter = ResultPresenter(language: language)
        let result = presenter.screen(report, outcome: .saved, plan: plan)
        #expect(result.semanticsPassed == true)
        #expect(result.semantics.contains("1"), "\(result.semantics)")
        let row = try #require(result.rows.first { $0.id == range2.rawValue })
        #expect(
            row.detail?.contains(language == .ru ? "было 4, стало 0" : "4 before, 0 now") == true,
            "\(row.detail ?? "-")")
        #expect(planRawKeys(in: result) == [])
    }

    @Test(arguments: ReportLanguage.allCases)
    func withoutASheetTheReportDoesNotSayItPassed(language: ReportLanguage) async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let file = try folder.copy("PKG-003/pos_calcchain.xlsx")
        let (_, found) = await openedSession(file)
        let model = try #require(found)
        await model.settle()
        model.requestSave()
        model.save(to: folder.url.appending(path: "copy.xlsx"))
        await model.writeTask?.value
        guard case .result(let report) = model.phase else {
            Issue.record("phase \(model.phase)")
            return
        }
        let result = ResultPresenter(language: language).screen(report, outcome: .saved, plan: nil)
        #expect(result.semanticsPassed == nil)
        #expect(result.semantics.contains(language == .ru ? "не менялись" : "No sheet was changed"))
    }

    /// A dry run of an operation alone that takes nothing off takes it out; a figure of its module does not.
    @Test func notOfferedIsAMeasuredZero() {
        let zero = PlanSeparate(bytes: 0, isMeasured: true, isApproximate: false)
        let guess = PlanSeparate(bytes: 0, isMeasured: false, isApproximate: false)
        let pending = PlanSeparate(bytes: 0, isMeasured: false, isApproximate: true)
        #expect(PlanPresenter.notOffered([range1: zero, range2: guess, range3: pending]) == [range1])
    }
}
