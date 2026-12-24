import AppKit
import Foundation
import SwiftUI
import Testing
import XLCore
import XLModules
import XLPackage
import XLReport

@testable import XLApp

// The card of STYLE-003 and its result (design 5.2, 4.6). With XLOPT_PLAN_SNAPSHOTS=<folder> the pictures are written.

private let styles = NamedStyleOptimizer.opportunityID
private let equal = NamedStyleMergeOptimizer.opportunityID
private let source = PlanSource(name: "book.xlsx", size: 40_000)

/// As many unused styles as asked, whatever the book holds: for the card only.
private struct ManyStyles: Optimizer {
    let id = NamedStyleOptimizer.moduleID
    let unused: Int
    let names: [String]

    func propose(_ package: any ReadOnlyPackage, context: AnalysisContext) async throws -> OptimizerOutput {
        let normal = StyleName(sample: 0, isUnused: false)
        let basis = StyleBasis(
            part: PartName(rawValue: "/xl/styles.xml"), samples: unused + 1, formats: 1,
            formatsBySample: [1] + Array(repeating: 0, count: unused),
            names: [normal] + (1...unused).map { StyleName(sample: UInt32($0), isUnused: true) })
        let opportunity = OptimizationOpportunity(
            id: styles, module: id, risk: .low,
            heuristic: SizeEstimate(bytes: 900, confidence: Fixed1(rounding: 0.5)),
            changeSet: ChangeSet([], styles: StyleChange(basis: basis, part: .unusedNames)))
        return OptimizerOutput(
            opportunities: [opportunity], examples: [styles: names.map { OperationExample(name: $0) }])
    }
}

@MainActor private func settled(_ file: URL) async throws -> OptimizationModel {
    let (_, found) = await openedSession(file)
    let model = try #require(found)
    await model.settle()
    return model
}

/// The card before the write, the result after it, and the copy.
@MainActor private func written(
    _ path: String, only: Set<OpportunityID>? = nil, _ language: ReportLanguage, in folder: Workfolder
) async throws -> (plan: PlanScreen, result: ResultScreen, copy: URL) {
    let model = try await settled(try folder.copy(path))
    if let only {
        for id in model.selection.symmetricDifference(only).sorted() {
            // the names are ticked by their one card
            model.toggle(id.rawValue.hasPrefix("NAME-") ? NameCardID.card : id)
            await model.settle()
        }
    }
    let plan = try #require(model.planScreen(source: source, language: language))
    let copy = folder.url.appending(path: "copy.\(URL(filePath: path).pathExtension)")
    model.requestSave()
    if case .confirming(let asked) = model.phase { model.confirm(Set(asked)) }
    model.save(to: copy)
    await model.writeTask?.value
    guard case .result(let report) = model.phase else { throw PlannedBookError.noPackage("\(model.phase)") }
    let result = OptimizeSection.resultScreen(
        report, outcome: .saved, context: OptimizeContext(model: model, source: source), language: language)
    return (plan, result, copy)
}

@MainActor private func snapshot(_ view: some View, _ name: String, width: Double = 900) throws {
    for (theme, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
        let host = NSHostingView(rootView: view.frame(width: width).background(Color(.windowBackgroundColor)))
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let picture = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: picture)
        #expect(picture.pixelsWide % Int(width) == 0, "\(name): wider than the page")
        if let folder = ProcessInfo.processInfo.environment["XLOPT_PLAN_SNAPSHOTS"] {
            try #require(picture.representation(using: .png, properties: [:]))
                .write(to: URL(filePath: folder).appending(path: "\(name)-\(Int(width))-\(theme).png"))
        }
    }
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

@MainActor @Suite(.serialized) struct StylePlanTests {
    @Test(arguments: ReportLanguage.allCases)
    func theCard(language: ReportLanguage) async throws {
        let ru = language == .ru
        let model = try await settled(AnalysisFixtures.url("STYLE-003/pos_basic.xlsx"))
        let plan = try #require(model.planScreen(source: source, language: language))
        let card = try #require(plan.cards.first { $0.id == styles })
        #expect(card.isSelected && card.risk == .low && card.warning == nil && card.summary != nil)
        #expect(card.title == (ru ? "Удаление неиспользуемых стилей ячеек" : "Removal of unused cell styles"))
        #expect(card.figure.bytes != nil)
        let text = ReportText(language: language)
        #expect(
            OptimizeCard.planned(card.counts, text)
                == [ru ? "Неиспользуемых стилей ячеек: 2 из 4" : "Unused cell styles: 2 of 4"])
        #expect(card.notes == [ru ? "Например: «Bar», «Baz»" : "For example: “Bar”, “Baz”"])
        #expect(card.spoken.contains(card.notes[0]))
        #expect(planRawKeys(in: plan) == [])
        try snapshot(OptimizePlanView(screen: plan, text: text).padding(24), "card-\(language.rawValue)")
    }

    @Test(arguments: ReportLanguage.allCases)
    func aBookWithMacros(language: ReportLanguage) async throws {
        let model = try await settled(AnalysisFixtures.url("STYLE-003/pos_macro_book.xlsm"))
        let plan = try #require(model.planScreen(source: source, language: language))
        let card = try #require(plan.cards.first { $0.id == styles })
        #expect(!card.isSelected && card.risk == .medium && card.warning != nil && !card.notes.isEmpty)
        try snapshot(
            OptimizePlanView(screen: plan, text: ReportText(language: language)).padding(24),
            "card-macros-\(language.rawValue)")
    }

    /// The card and the sheet of confirmations say whether the macros were searched for the names.
    @Test(arguments: [
        ("pos_macro_says_name.xlsm", "vba", ["искались в тексте макросов", "were searched"]),
        ("pos_macro_unreadable.xlsm", "vbaUnreadable", ["имена стилей в них не проверены", "could not be read"]),
    ])
    func whatTheSearchOfTheMacrosGave(file: String, code: String, words: [String]) async throws {
        let model = try await settled(AnalysisFixtures.url("STYLE-003/\(file)"))
        for (language, word) in zip([ReportLanguage.ru, .en], words) {
            let plan = try #require(model.planScreen(source: source, language: language))
            let card = try #require(plan.cards.first { $0.id == styles })
            #expect(card.warning?.contains(word) == true, "\(card.warning ?? "")")
            #expect(!plan.notDone.contains { $0.code == "STYLE-003.\(code)" })
            let sheet = ConfirmationPresenter(language: language)
                .presentation(proposal: try #require(model.proposal), selection: [styles])
            #expect(sheet.warnings.contains { $0.contains(word) }, "\(sheet.warnings)")
        }
    }

    /// From 1 000 styles on the card promises a faster save; a long or broken name keeps to its line.
    @Test(arguments: ReportLanguage.allCases)
    func aGreatManyStyles(language: ReportLanguage) async throws {
        let faster =
            language == .ru ? "Сохранение книги в Excel станет быстрее." : "Excel will save the workbook faster."
        let names = ["Обычный 2", "Comma [0] 3", "a\nb", String(repeating: "Ж", count: 255), "20% - Accent1 7", "6th"]
        for (count, says) in [(999, false), (1_000, true), (12_345, true)] {
            let book = try await PlannedBook(
                "STYLE-003/pos_basic.xlsx", optimizers: [ManyStyles(unused: count, names: names)])
            let counts = OptimizationCounts.counts(of: book.proposal.opportunities, sheets: [])
            #expect(counts[styles] == [OptimizationCount(what: .styles, before: Int64(count + 1), after: 1)])
            let plan = PlanPresenter(language: language).screen(await book.input(counts: counts))
            let card = try #require(plan.cards.first { $0.id == styles })
            #expect(card.notes.contains(faster) == says, "\(count)")
            let example = try #require(card.notes.first)
            #expect(!example.contains("\n") && !example.contains("6th"))
            #expect(example.contains(String(repeating: "Ж", count: 40) + "…"))
            #expect(!example.contains(String(repeating: "Ж", count: 41)))
            if count > 1_000 {
                try snapshot(
                    OptimizePlanView(screen: plan, text: ReportText(language: language)).padding(24),
                    "card-many-\(language.rawValue)")
            }
        }
    }

    /// The screen says how many styles went, `validate` finds as many, and nothing is said about names or "0 sheets".
    @Test(arguments: ReportLanguage.allCases)
    func theResult(language: ReportLanguage) async throws {
        let ru = language == .ru
        let folder = try Workfolder()
        defer { folder.remove() }
        let done = try await written("STYLE-003/pos_basic.xlsx", only: [styles], language, in: folder)
        let row = try #require(done.result.rows.first { $0.id == styles.rawValue })
        #expect(row.detail == (ru ? "Удалено неиспользуемых стилей ячеек: 2" : "Unused cell styles removed: 2"))
        #expect(
            done.result.semantics
                == (ru
                    ? "Стили проверены: у каждого формата ячейки тот же вид."
                    : "Styles checked: every cell format looks the same."))
        #expect(done.result.semanticsPassed == true)
        #expect(planRawKeys(in: done.result) == [])
        #expect(!"\(done.result)".contains("Baz"))
        try snapshot(resultView(done.result, language), "result-\(language.rawValue)")

        let service = RunnerService()
        let old = try #require(
            try await service.run(AnalysisFixtures.url("STYLE-003/pos_basic.xlsx")) { _ in }.preflight)
        let new = try #require(try await service.run(done.copy) { _ in }.preflight)
        let answer = try #require(try await BookComparison.answer(source: old, copy: new))
        #expect(answer.result.removedStyleCount == 2)
    }

    /// STYLE-002 is MEDIUM, not ticked, asks for its own word and promises no speed (design 5.2, 5).
    @Test(arguments: ReportLanguage.allCases)
    func theCardAndTheResultOfTheMerge(language: ReportLanguage) async throws {
        let ru = language == .ru
        let model = try await settled(AnalysisFixtures.url("STYLE-002/pos_merge_basic.xlsx"))
        let plan = try #require(model.planScreen(source: source, language: language))
        let card = try #require(plan.cards.first { $0.id == equal })
        #expect(!card.isSelected && card.risk == .medium)
        #expect(
            card.title == (ru ? "Объединение одинаковых стилей ячеек" : "Merging of identical cell styles"))
        #expect(
            card.summary
                == (ru
                    ? "Вид ячеек не изменится, у части ячеек сменится имя стиля."
                    : "Cells will look the same; some will have another style name."))
        #expect(
            card.warning
                == (ru
                    ? "Правка общего стиля изменит все его ячейки." : "Editing a merged style changes all its cells."))
        #expect(
            OptimizeCard.planned(card.counts, ReportText(language: language))
                == [
                    ru
                        ? "Стилей ячеек, которые выглядят так же, как другие: 1 из 3"
                        : "Cell styles that look like another one: 1 of 3"
                ])
        #expect(card.notes == [ru ? "Например: «Alpha 2»" : "For example: “Alpha 2”"])
        #expect(planRawKeys(in: plan) == [])
        try snapshot(
            OptimizePlanView(screen: plan, text: ReportText(language: language)).padding(24),
            "card-merge-\(language.rawValue)")

        model.toggle(equal)
        await model.settle()
        model.requestSave()
        guard case .confirming(let asked) = model.phase else {
            Issue.record("nothing was asked: \(model.phase)")
            return
        }
        #expect(asked == [.namedStyleMerge])
        // add-ins, macros and Ctrl+End are said before the word is given
        let question = ConfirmationPresenter(language: language).item(.namedStyleMerge, sheets: 0).text
        for word in ru ? ["Надстройки", "молча", "Ctrl+End"] : ["Add-ins", "silently", "Ctrl+End"] {
            #expect(question.contains(word), "\(word)")
        }

        let folder = try Workfolder()
        defer { folder.remove() }
        let done = try await written("STYLE-002/pos_merge_basic.xlsx", only: [equal], language, in: folder)
        let row = try #require(done.result.rows.first { $0.id == equal.rawValue })
        #expect(
            row.detail
                == (ru ? "Объединено стилей ячеек с такими же: 1" : "Cell styles merged with identical ones: 1"))
        #expect(
            done.result.semantics
                == (ru
                    ? "Стили проверены: у каждого формата ячейки тот же вид."
                    : "Styles checked: every cell format looks the same."))
        #expect(planRawKeys(in: done.result) == [])
        try snapshot(resultView(done.result, language), "result-merge-\(language.rawValue)")
    }

    /// Names alone change no sheet either.
    /// Without the cleanup of unused styles the merge takes them too, and with it only what is left: the card and the
    /// total follow the tick, before and after the dry run; the cards stay where they are.
    @Test func theFigureOfTheMergeFollowsTheOtherTick() async throws {
        let model = try await settled(AnalysisFixtures.url("STYLE-002/pos_merge_into_normal_unused.xlsx"))
        let text = Localizer(language: .en)
        func plan() throws -> PlanScreen { try #require(model.planScreen(source: source, language: .en)) }
        func size() throws -> String { try #require(plan().cards.first { $0.id == equal }?.detail) }
        let offers = try #require(model.proposal).opportunities
        let merge = try #require(offers.first { $0.id == equal })
        let after = try #require(merge.heuristicAfter)
        #expect(after.other == styles && after.estimate.bytes < (merge.heuristic?.bytes ?? 0))

        #expect(model.selection.contains(styles) && !model.selection.contains(equal))
        #expect(try size().contains(text.byteCount(after.estimate.bytes)))
        let order = try plan().cards.map(\.id)
        let gross = model.gross?.bytes

        model.toggle(styles)
        #expect(try plan().cards.map(\.id) == order)
        await model.settle()
        #expect(try size().contains(text.byteCount(merge.heuristic?.bytes ?? 0)))
        #expect(try plan().cards.map(\.id) == order)
        #expect(model.gross?.bytes == gross)
    }

    @Test func namesAloneAreNotSheets() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let broken = opportunityID("NAME-001.broken")
        let done = try await written("NAME-001/pos_ref_error.xlsx", only: [broken], .en, in: folder)
        #expect(done.result.semantics.hasPrefix("Nothing in the copy mentions the removed names"))
        #expect(!done.result.semantics.contains("Sheets checked") && !done.result.semantics.contains("Styles"))
    }
}
