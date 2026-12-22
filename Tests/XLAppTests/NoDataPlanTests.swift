import Foundation
import Testing
import XLCore
import XLModules
import XLReport

@testable import XLApp

// The clearing of sheets without data in the app (decision on В-2): a card, a confirmation and a result of its own.

private let noData = RangeTrimOptimizer.noDataID
private let source = PlanSource(name: "book.xlsx", size: 40_000)

@MainActor private func settled(
    _ file: URL
) async throws -> (session: AnalysisSession, model: OptimizationModel) {
    let (session, found) = await openedSession(file)
    let model = try #require(found)
    await model.settle()
    return (session, model)
}

/// The selection becomes exactly `wanted`, by clicks.
@MainActor private func select(_ wanted: Set<OpportunityID>, _ model: OptimizationModel) async {
    for id in model.selection.symmetricDifference(wanted).sorted() {
        model.toggle(id)
        await model.settle()
    }
}

@MainActor private func screen(_ model: OptimizationModel, _ language: ReportLanguage) throws -> PlanScreen {
    try #require(model.planScreen(source: source, language: language))
}

private func stays(_ notes: [PlanNote]) -> [PlanNote] {
    notes.filter { $0.code.hasPrefix("RANGE-001.tailNoData") || $0.code.hasPrefix("RANGE-001.noData") }
}

@MainActor
@Suite(.serialized) struct NoDataPlanTests {
    @Test(arguments: ReportLanguage.allCases)
    func theCardIsOfItsOwnAndNotSelected(language: ReportLanguage) async throws {
        let run = try await settled(AnalysisFixtures.url("RANGE-001/pos_data_and_form.xlsx"))
        let plan = try screen(run.model, language)
        let card = try #require(plan.cards.first { $0.id == noData })
        #expect(!card.isSelected && card.risk == .medium)
        #expect(card.title == (language == .ru ? "Очистка листов без данных" : "Cleaning of sheets without data"))
        #expect(card.summary != nil)
        #expect(card.warning?.contains(language == .ru ? "бланки" : "blank forms") == true)
        let names = run.model.sheetNames.values
        let line = try #require(card.sheets)
        #expect(names.contains { line.contains($0) } && card.allSheets.isEmpty, "\(line)")
        #expect(card.spoken.contains(line))
        #expect(card.detail?.isEmpty == false)
        #expect(stays(plan.notDone).count == 1)
        #expect(planRawKeys(in: plan) == [])

        await select(run.model.selection.union([noData]), run.model)
        let chosen = try screen(run.model, language)
        #expect(stays(chosen.notDone).isEmpty, "\(chosen.notDone)")
        #expect(run.model.requiredConfirmations == [.blankSheetFormats])
        #expect(planRawKeys(in: chosen) == [])
    }

    @Test func aBookWithMacrosAsksTwice() async throws {
        let run = try await settled(AnalysisFixtures.url("RANGE-001/pos_form_macros.xlsm"))
        await select([noData], run.model)
        #expect(run.model.requiredConfirmations == [.blankSheetFormats, .usedRangeChange])
        let card = try #require(try screen(run.model, .ru).cards.first { $0.id == noData })
        #expect(card.warning?.contains("Макрос") == true, "\(card.warning ?? "-")")
    }

    @Test func aLongListOfSheetsIsFolded() {
        let names = ["A", "B", "C", "D", "E"]
        #expect(PlanPresenter(language: .ru).sheetLine(names) == "Листы: «A», «B», «C» и ещё 2")
        #expect(PlanPresenter(language: .en).sheetLine(names) == "Sheets: “A”, “B”, “C” and 2 more")
        #expect(PlanPresenter(language: .en).sheetLine(["A"]) == "Sheets: “A”")
        #expect(PlanPresenter(language: .en).sheetLine([]) == nil)
    }

    /// Alone, beside RANGE-001 and with everything: the figure of the plan is what the write gave, and the rows of
    /// the result add up to it.
    @Test(arguments: ["alone", "withRange001", "everything"])
    func theSumsAreTrue(_ mix: String) async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let run = try await settled(try folder.copy("RANGE-001/pos_data_and_form.xlsx"))
        let offered = Set(try #require(run.model.proposal).opportunities.map(\.id)).subtracting(run.model.notOffered)
        let wanted: Set<OpportunityID> =
            switch mix {
            case "alone": [noData]
            case "withRange001": [noData, OpportunityID(rawValue: "RANGE-001")]
            default: offered
            }
        try #require(wanted.isSubset(of: offered))
        await select(wanted, run.model)
        let plan = try screen(run.model, .en)
        let total = try #require(plan.total)
        #expect(total.status == .exact)

        run.model.requestSave()
        if case .confirming(let asked) = run.model.phase { run.model.confirm(Set(asked)) }
        run.model.save(to: folder.url.appending(path: "copy.xlsx"))
        await run.model.writeTask?.value
        guard case .result(let report) = run.model.phase else {
            Issue.record("phase \(run.model.phase)")
            return
        }
        #expect(total.savedBytes == report.saved)
        let result = OptimizeSection.resultScreen(
            report, outcome: .saved, context: OptimizeContext(model: run.model, source: source), language: .en)
        #expect(result.rows.reduce(0) { $0 + $1.bytes } == report.saved)
        let row = try #require(result.rows.first { $0.id == noData.rawValue })
        #expect(row.detail?.hasPrefix("Sheets: ") == true, "\(row.detail ?? "-")")
        #expect(
            !result.notDone.contains { $0.text.contains("has no data") || $0.text.contains("without data") },
            "\(result.notDone)")
        #expect(result.semanticsPassed == true)

        let exported = String(decoding: try run.session.exportOptimization(.json).data, as: UTF8.self)
        #expect(exported.contains("RANGE-001.noDataCleared") && !exported.contains("RANGE-001.tailNoData"))
    }

    @Test(arguments: ReportLanguage.allCases)
    func leftOutItIsSaidOnce(language: ReportLanguage) async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let run = try await settled(try folder.copy("RANGE-001/pos_data_and_form.xlsx"))
        run.model.requestSave()
        run.model.save(to: folder.url.appending(path: "copy.xlsx"))
        await run.model.writeTask?.value
        guard case .result(let report) = run.model.phase else {
            Issue.record("phase \(run.model.phase)")
            return
        }
        let result = OptimizeSection.resultScreen(
            report, outcome: .saved, context: OptimizeContext(model: run.model, source: source), language: language)
        let about = result.notDone.filter {
            $0.text.contains(language == .ru ? "не содержит данных" : "has no data")
        }
        #expect(about.count == 1, "\(result.notDone)")
        let exported = String(decoding: try run.session.exportOptimization(.json).data, as: UTF8.self)
        #expect(exported.contains("RANGE-001.tailNoData") && !exported.contains("RANGE-001.noDataCleared"))
    }
}
