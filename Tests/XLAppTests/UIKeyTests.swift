import Testing

@testable import XLApp
@testable import XLReport

@Suite struct UIKeyTests {
    @Test(arguments: UIKey.allCases, ReportLanguage.allCases)
    func everyKeyHasWords(key: UIKey, language: ReportLanguage) {
        #expect(Localizer(language: language).hasText(for: key.rawValue))
    }

    /// The other direction: no `ui.` key of the tables is left without a case.
    @Test(arguments: ReportLanguage.allCases)
    func everyInterfaceTextHasAKey(language: ReportLanguage) {
        let table = language == .ru ? GeneratedStrings.ru : GeneratedStrings.en
        let texts = Set(table.keys.filter { $0.hasPrefix("ui.") })

        #expect(texts == Set(UIKey.allCases.map(\.rawValue)))
    }
}
