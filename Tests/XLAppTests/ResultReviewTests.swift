import Foundation
import Testing
import XLReport

@testable import XLApp
@testable import XLCore

// The findings of the final review of 0.3 in the app (T36: В-3, М-1, М-2, М-5, М-6, М-7).

/// The model after a real write of `fixture`, with `toggled` clicked in the plan first.
@MainActor private func written(
    _ fixture: String, toggled: [String], in folder: Workfolder
) async throws -> (session: AnalysisSession, model: OptimizationModel, report: ExecutionReport) {
    let (session, found) = await openedSession(try folder.copy(fixture))
    let model = try #require(found)
    await model.settle()
    for id in toggled {
        model.toggle(try #require(model.id(id)))
        await model.settle()
    }
    model.requestSave()
    if case .confirming(let asked) = model.phase { model.confirm(Set(asked)) }
    model.save(to: folder.url.appending(path: "copy.xlsx"))
    await model.writeTask?.value
    guard case .result(let report) = model.phase else { throw ExportError.noReport }
    return (session, model, report)
}

private let source = PlanSource(name: "book.xlsx", size: 40_000)

@MainActor
@Suite(.serialized) struct ResultReviewTests {
    /// The section is made again when the user comes back to it: nothing of the result may live in the view.
    @Test(arguments: ReportLanguage.allCases)
    func theResultKeepsItsPlanAndAnotherBookDoesNotGetIt(language: ReportLanguage) async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let run = try await written("RANGE-002/pos_row_style.xlsx", toggled: ["RANGE-002", "PKG-001"], in: folder)
        func again() -> ResultScreen {
            OptimizeSection.resultScreen(
                run.report, outcome: .saved, context: OptimizeContext(model: run.model, source: source),
                language: language)
        }
        let first = again()
        let row = try #require(first.rows.first { $0.id == "RANGE-002" })
        #expect(row.detail?.contains(language == .ru ? "было 4, стало 0" : "4 before, 0 now") == true)
        #expect(!first.notDone.isEmpty)
        #expect(again() == first)

        run.session.open([try folder.copy("PKG-003/pos_calcchain.xlsx")])
        await run.session.task?.value
        let next = try #require(run.session.optimization)
        #expect(next !== run.model)
        await next.settle()
        #expect(next.savedPlanScreen(source: source, language: language) == nil)
        #expect(run.model.savedPlanScreen(source: source, language: language) == nil)
    }

    /// М-1: the menu saves from any section, so the panel itself carries the warning of the result screen.
    @Test func theExportOfAResultWarnsInThePanel() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let run = try await written("PKG-003/pos_calcchain.xlsx", toggled: [], in: folder)
        for kind in ExportKind.allCases {
            #expect(try run.session.exportOptimization(kind).warning == .optimizeExportWarning)
            #expect(try run.session.export(kind).warning == nil)
        }
    }

    /// М-2: the parts table says "changed" of a sheet, so the line under the check may not say it was not.
    @Test(arguments: ReportLanguage.allCases)
    func aSheetEditedWithoutL2IsNotSaidToBeUnchanged(language: ReportLanguage) async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let run = try await written(
            "META-001/pos_printer_settings.xlsx", toggled: ["META-001.printerSettings"], in: folder)
        #expect(run.report.l2 == nil)
        let screen = ResultPresenter(language: language).screen(run.report, outcome: .saved, plan: nil)
        #expect(screen.semanticsPassed == nil)
        #expect(screen.semantics.contains(language == .ru ? "параметры принтера" : "printer settings"))
    }

    /// L2 that found nothing changed by rule says so, and ticks nothing.
    @Test(arguments: ReportLanguage.allCases)
    func nothingToCompareIsSaidPlainly(language: ReportLanguage) async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let report = try await written("PKG-003/pos_calcchain.xlsx", toggled: [], in: folder).report
        let empty = ExecutionReport(
            target: report.target, selected: report.selected, sourceSize: report.sourceSize,
            resultSize: report.resultSize, sourceSHA256: report.sourceSHA256, parts: report.parts,
            becameZip64: report.becameZip64, l1: report.l1,
            l2: L2Report(sheetsChecked: 0, partsChecked: 0, differences: []), savings: report.savings,
            overhead: report.overhead, codecs: report.codecs, durations: report.durations)
        let screen = ResultPresenter(language: language).screen(empty, outcome: .saved, plan: nil)
        #expect(screen.semanticsPassed == nil)
        #expect(
            screen.semantics
                == (language == .ru ? "Листы скопированы без изменений." : "The sheets are copied unchanged."))
    }

    /// Enter goes on with the copy: Excel, without it Finder; without both, or without a copy, back to the plan.
    @Test func enterOpensTheCopyInExcel() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let report = try await written("PKG-003/pos_calcchain.xlsx", toggled: [], in: folder).report
        let excel = OpenInExcel(label: "Excel", hint: nil, open: { nil })
        func button(
            _ outcome: ResultScreen.Outcome, finder: Bool, excel: OpenInExcel?
        ) -> OptimizeResultView.DefaultButton {
            OptimizeResultView(
                screen: ResultPresenter(language: .en).screen(report, outcome: outcome, plan: nil),
                showInFinder: finder ? {} : nil, openInExcel: excel, toPlan: {}, toPlanLabel: "Plan",
                finderLabel: "Finder"
            ).defaultButton
        }
        #expect(button(.saved, finder: true, excel: excel) == .excel)
        #expect(button(.saved, finder: true, excel: nil) == .finder)
        #expect(button(.saved, finder: false, excel: nil) == .toPlan)
        #expect(button(.nothingToOptimize, finder: true, excel: excel) == .toPlan)
    }

    /// The first line under the sizes is about values, formulas and the look, the second about the file.
    @Test(arguments: ReportLanguage.allCases)
    func theSheetsAreSaidBeforeTheFile(language: ReportLanguage) async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let report = try await written("RANGE-002/pos_row_style.xlsx", toggled: ["RANGE-002"], in: folder).report
        let screen = ResultPresenter(language: language).screen(report, outcome: .saved, plan: nil)
        let view = OptimizeResultView(screen: screen, toPlan: {}, toPlanLabel: "Plan", finderLabel: "Finder")
        let words = Localizer(language: language).string(
            UIKey.optimizeResultSemanticsPassed.rawValue, [.integer(Int64(report.l2?.sheetsChecked ?? 0))])

        #expect(view.checkLines.map(\.words) == [words, screen.verification])
        #expect(view.checkLines.map(\.symbol) == ["checkmark.circle", "checkmark.circle"])
    }

    /// The card of the names holds groups, and the report names the groups: "not selected" is said of the card only
    /// when none was, and of the groups that were left when some were. The exported report says the same.
    @Test(arguments: [[], ["broken"], ["broken", "ordinary"]], ReportLanguage.allCases)
    func theGroupsOfNamesThatWereLeft(taken: [String], language: ReportLanguage) async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let ids = ["broken", "ordinary"].map { OpportunityID(rawValue: "NAME-001." + $0) }
        // "broken" is ticked in the card from the start
        var clicks: [OpportunityID] = taken.isEmpty ? [] : [NameCardID.card]
        if taken.contains("ordinary") { clicks.append(ids[1]) }
        let (session, found) = await openedSession(try folder.copy("NAME-001/pos_groups_all.xlsx"))
        let model = try #require(found)
        await model.settle()
        for id in clicks {
            model.toggle(id)
            await model.settle()
        }
        model.requestSave()
        if case .confirming(let asked) = model.phase { model.confirm(Set(asked)) }
        model.save(to: folder.url.appending(path: "copy.xlsx"))
        await model.writeTask?.value
        guard case .result(let report) = model.phase else { throw ExportError.noReport }
        try #require(report.selected.filter(ids.contains).count == taken.count)

        let context = OptimizeContext(model: model, source: source)
        let words = Localizer(language: language)
        let presenter = PlanPresenter(language: language)
        func line(_ name: String) -> String {
            words.string(UIKey.optimizeResultNotSelected.rawValue, [.literal(name)])
        }
        let card = line(words.t(.optimizeNamesTitle))
        let groups = ids.map { line(presenter.cardTitle($0)) }
        let expected = taken.isEmpty ? [card] : taken.count == 1 ? [groups[1]] : []
        // the screen without a copy is made of the same lines
        for outcome in [ResultScreen.Outcome.saved, .nothingToOptimize] {
            let screen = OptimizeSection.resultScreen(report, outcome: outcome, context: context, language: language)
            #expect(screen.notDone.map(\.text).filter(([card] + groups).contains) == expected)
        }

        // the exported report goes by the groups themselves
        let exported = try JSONDecoder().decode(
            OptimizationReport.self, from: try session.exportOptimization(.json).data)
        #expect(
            exported.opportunities.filter { ids.contains($0.id) && $0.selected }.map(\.id)
                == ids.prefix(taken.count).map { $0 })
    }

    /// М-5: one operation shares its saving with nobody.
    @Test func theSharedPartIsSaidOfTwoOperationsOnly() async throws {
        let book = try await PlannedBook("PKG-003/pos_calcchain.xlsx")
        let size = try #require(book.size)
        for count in [1, 2] {
            let chosen = Set(book.proposal.opportunities.map(\.id).sorted().prefix(count))
            try #require(chosen.count == count)
            let estimate = try SavingsEstimateSample.make(
                selected: chosen, sourceSize: size, resultSize: size - 10)
            let screen = PlanPresenter(language: .en).screen(
                await book.input(
                    selection: chosen, status: .exact, chosen: estimate,
                    selected: PlanAmount(bytes: 1_000, isApproximate: false)))
            #expect((screen.total?.sharedNote != nil) == (count > 1), "\(count)")
        }
    }

    /// М-6: Execution does not name the damaged parts.
    @Test(arguments: ReportLanguage.allCases)
    func damageWithoutNamedPartsIsNotZeroParts(language: ReportLanguage) async throws {
        let book = try await PlannedBook("PKG-003/pos_calcchain.xlsx")
        let screen = PlanPresenter(language: language).screen(await book.input(integrity: .damaged([])))
        let banner = try #require(screen.banners.first)
        #expect(banner.kind == .error && banner.details.isEmpty)
        #expect(!banner.text.contains("0"), "\(banner.text)")
    }

    /// М-7: 99.6 % saved is not the whole file.
    @Test(arguments: ReportLanguage.allCases)
    func allButTheWholeFileIsNotOneHundredPercent(language: ReportLanguage) async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let run = try await written("PKG-003/pos_calcchain.xlsx", toggled: [], in: folder)
        var object = try #require(
            JSONSerialization.jsonObject(with: try JSONEncoder().encode(run.report)) as? [String: Any])
        object["sourceSize"] = 1_000
        object["resultSize"] = 4
        let report = try JSONDecoder().decode(
            ExecutionReport.self, from: JSONSerialization.data(withJSONObject: object))
        let expected = language == .ru ? "99\u{A0}%" : "99%"

        let result = ResultPresenter(language: language).screen(report, outcome: .saved, plan: nil)
        #expect(result.savedText.hasSuffix("(\u{2212}" + expected + ")"), "\(result.savedText)")
        #expect(result.spoken.contains(expected))

        let book = try await PlannedBook("PKG-003/pos_calcchain.xlsx")
        let all = Set(book.proposal.opportunities.map(\.id))
        let estimate = try SavingsEstimateSample.make(selected: all, sourceSize: 1_000, resultSize: 4)
        let plan = PlanPresenter(language: language).screen(
            await book.input(selection: all, status: .exact, chosen: estimate))
        #expect(plan.total?.savedText.hasSuffix("(\u{2212}" + expected + ")") == true)
    }
}
