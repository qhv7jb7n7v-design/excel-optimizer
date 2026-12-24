import Foundation
import Testing
import XLCore
import XLModules
import XLReport

@testable import XLApp

@Suite struct ResultPresenterTests {
    private static let languages = ReportLanguage.allCases

    /// The real write of `fixture` into a temporary folder, as the app does it.
    private static func written(_ fixture: String, selection: Set<OpportunityID>? = nil) async throws
        -> (ExecutionReport, PlannedBook)
    {
        let book = try await PlannedBook(fixture)
        let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let chosen = selection ?? book.proposal.defaultSelection
        let report = try await book.session.execute(
            chosen, granted: Set(book.proposal.requiredConfirmations(for: chosen)),
            to: .replacementDirectory(folder.appending(path: "copy.xlsx")), progress: NoExecutionProgress())
        return (report, book)
    }

    /// The report with other figures: `ExecutionReport` has no public initializer, it is `Codable`.
    private static func altered(_ report: ExecutionReport, _ change: (inout [String: Any]) -> Void) throws
        -> ExecutionReport
    {
        let data = try JSONEncoder().encode(report)
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        change(&object)
        return try JSONDecoder().decode(ExecutionReport.self, from: JSONSerialization.data(withJSONObject: object))
    }

    @Test(arguments: languages)
    func theSumOfTheRowsIsWhatWasSaved(language: ReportLanguage) async throws {
        let (report, _) = try await Self.written("PKG-003/pos_calcchain.xlsx")
        let screen = ResultPresenter(language: language).screen(report, outcome: .saved, plan: nil)

        #expect(screen.outcome == .saved)
        #expect(screen.savedBytes == report.saved && report.saved > 0)
        #expect(screen.rows.reduce(0) { $0 + $1.bytes } == screen.savedBytes)  // Σ savings + overhead = saved
        #expect(screen.rows.filter { !$0.isService }.count == report.savings.count)
        #expect(screen.bars.map(\.bytes) == [report.sourceSize, report.resultSize])
        #expect(screen.bars[0].fraction == 1 && screen.bars[1].fraction < 1)
        #expect(planRawKeys(in: screen) == [])
        #expect(screen.fileName == "copy.xlsx")
        #expect(screen.verificationPassed && screen.verification.contains("\(report.l1.partsChecked)"))
        #expect(screen.details.sha256.contains(report.sourceSHA256))
        #expect(screen.details.parts.count == report.parts.count)
        #expect(screen.savedText.hasPrefix("\u{2212}") && screen.savedText.contains("%"))
    }

    @Test(arguments: languages)
    func theSumHoldsWhenAnOperationMadeTheFileLargerAndThereIsOverhead(language: ReportLanguage) async throws {
        let (real, _) = try await Self.written("PKG-003/pos_calcchain.xlsx")
        let saved = real.saved
        let report = try Self.altered(real) { object in
            var savings = (object["savings"] as? [[String: Any]]) ?? []
            savings[0]["bytes"] = saved + 40  // the first operation took more than all...
            object["savings"] = Array(savings.prefix(1))
            object["overhead"] = -40  // ...and the service bytes are negative
            object["becameZip64"] = true
        }
        #expect(report.savings.reduce(0) { $0 + $1.bytes } + report.overhead == report.saved)
        let screen = ResultPresenter(language: language).screen(report, outcome: .saved, plan: nil)

        #expect(screen.rows.reduce(0) { $0 + $1.bytes } == screen.savedBytes)
        let service = try #require(screen.rows.last)
        #expect(service.isService && service.bytes == -40 && service.text.hasPrefix("+"))
        #expect(screen.details.zip64 != nil)
    }

    /// The column is the change of the size: a minus for a saving, a plus for a row that grew. What is said names the
    /// growth and never calls it "the same".
    @Test(arguments: languages)
    func aFileThatGrewIsSaidToHaveGrown(language: ReportLanguage) async throws {
        let (real, _) = try await Self.written("PKG-003/pos_calcchain.xlsx")
        let presenter = ResultPresenter(language: language)
        func screen(growth: Int64) throws -> ResultScreen {
            let report = try Self.altered(real) { object in
                var savings = (object["savings"] as? [[String: Any]]) ?? []
                savings[0]["bytes"] = -growth
                object["savings"] = Array(savings.prefix(1))
                object["overhead"] = 0
                object["resultSize"] = real.sourceSize + growth
            }
            return presenter.screen(report, outcome: .saved, plan: nil)
        }
        let grown = try screen(growth: 411)
        #expect(grown.spoken.contains(language == .ru ? "больше на 411" : "larger by 411"), "\(grown.spoken)")
        #expect(grown.rows.first?.text.hasPrefix("+411") == true)
        let same = try screen(growth: 0)
        #expect(same.spoken.contains(language == .ru ? "не изменился" : "is the same"), "\(same.spoken)")
        #expect(same.rows.first?.text.hasPrefix("0") == true)
        let smaller = try screen(growth: -100)
        #expect(smaller.spoken.contains(language == .ru ? "меньше на 100" : "smaller by 100"), "\(smaller.spoken)")
        #expect(smaller.rows.first?.text.hasPrefix("\u{2212}100") == true)
    }

    @Test(arguments: languages)
    func theServiceRowIsNotShownWhenItIsZero(language: ReportLanguage) async throws {
        let (real, _) = try await Self.written("PKG-003/pos_calcchain.xlsx")
        let saved = real.saved
        let report = try Self.altered(real) { object in
            var savings = (object["savings"] as? [[String: Any]]) ?? []
            savings[0]["bytes"] = saved
            object["savings"] = Array(savings.prefix(1))
            object["overhead"] = 0
        }
        let screen = ResultPresenter(language: language).screen(report, outcome: .saved, plan: nil)
        #expect(screen.rows.allSatisfy { !$0.isService })
        #expect(screen.rows.reduce(0) { $0 + $1.bytes } == screen.savedBytes)
    }

    @Test(arguments: languages)
    func nothingToOptimizeHasItsOwnText(language: ReportLanguage) async throws {
        let (report, _) = try await Self.written("PKG-003/pos_calcchain.xlsx")
        let presenter = ResultPresenter(language: language)
        let saved = presenter.screen(report, outcome: .saved, plan: nil)
        let nothing = presenter.screen(report, outcome: .nothingToOptimize, plan: nil)

        #expect(nothing.outcome == .nothingToOptimize)
        #expect(nothing.headline != saved.headline && nothing.spoken != saved.spoken)
        #expect(
            nothing.headline == (language == .ru ? "Оптимизировать здесь нечего" : "There is nothing to optimize here"))
        let explanation = try #require(nothing.explanation)
        #expect(explanation.contains(language == .ru ? "не изменён" : "not changed"))
        #expect(nothing.fileName == nil && nothing.path == nil)  // there is no copy
        // and nothing to look at in Excel; of a copy it is said that Excel has not opened it
        #expect(nothing.notExcel == nil)
        #expect(saved.notExcel == Localizer(language: language).t(.optimizeResultNotExcel))
        #expect(nothing.rows.isEmpty && nothing.bars.isEmpty && nothing.checks.isEmpty)
        #expect(planRawKeys(in: nothing) == [])
    }

    @Test(arguments: languages)
    func theChecksOfTheWriteAreNamedInWords(language: ReportLanguage) async throws {
        let (report, _) = try await Self.written("PKG-003/pos_calcchain.xlsx")
        let screen = ResultPresenter(language: language).screen(report, outcome: .saved, plan: nil)

        #expect(screen.checks.count == 8)
        #expect(screen.checks.allSatisfy { $0.passed })
        #expect(Set(screen.checks.map(\.label)).count == 8)
        let wording = ResultWording(language: language)
        for check in L1Check.allCases {  // the two of the rewriting too: they are named, if not shown
            let label = wording.label(check)
            #expect(!label.isEmpty && !label.hasPrefix("ui."), "\(check)")
        }
        #expect(screen.checksTitle.contains("8"))
    }

    @Test func theLanguagesDiffer() async throws {
        let (report, _) = try await Self.written("PKG-003/pos_calcchain.xlsx")
        let ru = ResultPresenter(language: .ru).screen(report, outcome: .saved, plan: nil)
        let en = ResultPresenter(language: .en).screen(report, outcome: .saved, plan: nil)
        #expect(ru.headline == "Копия сохранена и проверена")
        #expect(en.headline == "The copy is saved and checked")
        // an operation is called as on its card
        for (language, screen) in [(ReportLanguage.ru, ru), (.en, en)] {
            let names = screen.rows.filter { !$0.isService }.map(\.name)
            #expect(names == report.savings.map { PlanPresenter(language: language).cardTitle($0.id) })
            let title = Localizer(language: language).t(.optimizeOpPkg003Title)
            #expect(screen.rows.first { $0.id == "PKG-003" }?.name == title)
        }
        #expect(ru.rows.first?.name != en.rows.first?.name)
        #expect(ru.spoken.hasPrefix("Копия сохранена") && en.spoken.hasPrefix("The copy is saved"))
    }

    @Test(arguments: languages)
    func whatWasNotSelectedIsListedAsNotDone(language: ReportLanguage) async throws {
        let book = try await PlannedBook("PKG-003/pos_calcchain.xlsx")
        let all = book.proposal.opportunities.map(\.id)
        try #require(all.count > 1)
        let kept = try #require(all.first)
        let (report, _) = try await Self.written("PKG-003/pos_calcchain.xlsx", selection: [kept])
        let plan = PlanPresenter(language: language).screen(await book.input(selection: [kept]))
        let screen = ResultPresenter(language: language).screen(report, outcome: .saved, plan: plan)

        let skipped = plan.cards.filter { !$0.isSelected }
        #expect(!skipped.isEmpty)
        #expect(screen.notDone.count >= skipped.count)
        for card in skipped {
            #expect(screen.notDone.contains { $0.text.contains(card.title) })
        }
        #expect(screen.notDoneTitle.contains("\(screen.notDone.count)"))
        #expect(planRawKeys(in: screen) == [])
    }

    @Test func everyReasonOfAFailedCheckHasWordsInBothLanguages() throws {
        let source = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Sources/XLCore/Validation/L1Report.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        let body = try #require(
            text.components(separatedBy: "public enum L1Reason").last?
                .components(separatedBy: "public static func <").first)
        let names = body.split(whereSeparator: \.isNewline)
            .map { $0.split(separator: "/").first.map(String.init) ?? "" }  // drop the comments
            .flatMap { $0.replacingOccurrences(of: "case ", with: "").split(separator: ",") }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber } && !$0.contains("String") }
            .filter { L1Reason(rawValue: $0) != nil }
        #expect(names.count >= 43)
        for language in ReportLanguage.allCases {
            let localizer = Localizer(language: language)
            for name in names {
                #expect(localizer.hasText(for: "ui.optimize.l1.reason.\(name)"), "\(name) \(language)")
            }
        }
    }
}
