import Foundation
import Testing

@testable import XLApp
@testable import XLReport

/// The words of the adaptation of Google Sheets (`App-Google.xcstrings`), before there are screens for them. The same
/// rules as for those of the repair (design 7.2, section 4).
@Suite struct GoogleWordsTests {
    @Test(arguments: ReportLanguage.allCases)
    func theWordsAreThoseOfAReaderOfExcel(language: ReportLanguage) throws {
        let keys = UIKey.allCases.filter { $0.rawValue.hasPrefix("ui.google.") }
        #expect(!keys.isEmpty)
        let localizer = Localizer(language: language)
        for key in keys {
            let text = localizer.string(key.rawValue)
            for word in ["риск", "risk", "пакет", "package", "xml", "операци", "operation", "префикс", "prefix"] {
                #expect(!text.localizedCaseInsensitiveContains(word), "\(key.rawValue): \(word)")
            }
            for word in ["_xl", "DUMMYFUNCTION", "Google Sheets"] where language == .ru || word != "Google Sheets" {
                // the only words that say what the marks in the formulas of the list are
                let isExplained = word == "_xl" && key == .googleListPrefix
                #expect(text.contains(word) == isExplained, "\(key.rawValue): \(word)")
            }
            #expect(!text.contains("SheetSlim") || key.rawValue.hasPrefix("ui.google.failed."), "\(key.rawValue)")
            #expect(text.firstMatch(of: try Regex("[A-Z]+-[0-9]{3}")) == nil, "\(key.rawValue)")
        }
    }

    /// НФТ-5
    @Test func everyCheckboxSaysWhenNotToTickIt() {
        let keys: [UIKey] = [
            .googleQRecordText, .googleQDifferenceText, .googleQRewrittenText, .googleQValueText, .googleQErrorText,
        ]
        for key in keys {
            let isRecord = key == .googleQRecordText
            let russian = Localizer(language: .ru).string(key.rawValue)
            let english = Localizer(language: .en).string(key.rawValue)
            #expect(russian.contains(isRecord ? "Причин не отмечать нет" : "Не отмечайте, если"), "\(key)")
            #expect(english.contains(isRecord ? "no reason to leave this off" : "Leave this off if"), "\(key)")
        }
    }

    /// Every remark of the module has a title and an advice of its own.
    @Test func noTwoKeysSayTheSame() {
        for language in ReportLanguage.allCases {
            let localizer = Localizer(language: language)
            let texts = UIKey.allCases.map(\.rawValue).filter { $0.hasPrefix("ui.google.note.") }
                .map { localizer.string($0) }
            #expect(texts.count == 18 && Set(texts).count == texts.count)
        }
    }
}
