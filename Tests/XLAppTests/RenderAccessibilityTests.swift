import Testing
import XLCore
import XLReport

@testable import XLApp

// Design 1.7 §2: what VoiceOver is told. The words are checked here; that they are heard is checked by hand.

@MainActor @Suite struct RenderAccessibilityTests {
    private func words(
        _ state: AnalysisSession.State, _ language: ReportLanguage, openedFirstOf: Int? = nil
    ) -> String? {
        Announcement.words(for: state, openedFirstOf: openedFirstOf, localizer: Localizer(language: language))
    }

    @Test(arguments: ReportLanguage.allCases)
    func nothingIsSaidWithoutAnOutcome(language: ReportLanguage) {
        let progress = AnalysisProgress(fileName: "book.xlsx", fileSize: nil, modules: [])

        #expect(words(.empty, language) == nil)
        #expect(words(.analyzing(progress), language) == nil)
    }

    @Test func theEndOfAnAnalysisNamesTheFileAndItsVerdict() async throws {
        let result = try await RunnerService().run(AnalysisFixtures.url("F-01/neg_lo_encrypted.xlsx")) { _ in }

        #expect(
            words(.report(result), .en)
                == "Analysis finished. neg_lo_encrypted.xlsx. "
                + "Verdict: The file is encrypted or protected with a password.")
        #expect(
            words(.report(result), .ru)
                == "Анализ завершён. neg_lo_encrypted.xlsx. "
                + "Вердикт: Файл зашифрован или защищён паролем.")
    }

    @Test(arguments: ReportLanguage.allCases)
    func severalFilesAndNoticesAreSaidToo(language: ReportLanguage) throws {
        let report = try #require(words(.report(stubResult("a\nb.xlsx")), language, openedFirstOf: 3))
        let notice = try #require(words(.notice(.folder), language))

        #expect(report.contains("3"))
        #expect(!report.contains("\n"))
        #expect(!notice.isEmpty)
        #expect(!report.contains("ui.") && !report.contains("md.") && !notice.contains("ui."))
    }

    @Test(arguments: ReportLanguage.allCases, [Severity.error, .warning, .info])
    func theSymbolOfAFindingIsReadInTheSingular(language: ReportLanguage, severity: Severity) {
        let spoken = ReportText(language: language)(severity.spokenKey)

        #expect(!spoken.hasPrefix("ui."))
        #expect(spoken != ReportText(language: language).shared("md.severity.\(severity.rawValue)"))
    }
}
