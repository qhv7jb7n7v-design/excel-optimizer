import Foundation
import Testing
import XLCore

@testable import XLApp
@testable import XLReport

@Suite struct ContentTypesTests {
    private static func words(_ language: ReportLanguage) -> [(key: String, text: String)] {
        let table = language == .ru ? GeneratedStrings.ru : GeneratedStrings.en
        return UIKey.allCases.filter { $0.rawValue.hasPrefix("ui.repair.") }.flatMap { key -> [(String, String)] in
            switch table[key.rawValue] {
            case .text(let text): [(key.rawValue, text)]
            case .plural(let forms): forms.values.map { (key.rawValue, $0) }
            case nil: []
            }
        }
    }

    /// Design 7.2, section 4: no words of the format, codes and "risk"; the name of the app only where it is its fault.
    @Test(arguments: ReportLanguage.allCases)
    func theWordsAreThoseOfAReaderOfExcel(language: ReportLanguage) throws {
        let words = Self.words(language)
        #expect(!words.isEmpty)
        for (key, text) in words {
            for word in ["риск", "risk", "пакет", "package", "calcChain", "xml", "операци", "operation"] {
                #expect(!text.localizedCaseInsensitiveContains(word), "\(key): \(word)")
            }
            #expect(!text.contains("SheetSlim") || key.hasPrefix("ui.repair.failed."), "\(key)")
            #expect(text.firstMatch(of: try Regex("[A-Z]+-[0-9]{3}")) == nil, "\(key)")
        }
    }

    /// НФТ-5: a checkbox of a change that can be noticed says when not to tick it.
    @Test func everyCheckboxHasWordsAndSaysWhenNotToTickIt() throws {
        let google: Set<ConsentKind> = [.googleDifference, .formulaRewritten, .formulaToValue, .errorValue]
        for kind in ConsentKind.allCases {
            guard let words = kind.words else {
                #expect(google.contains(kind), "\(kind)")
                continue
            }
            let russian = Localizer(language: .ru).string(words.text.rawValue)
            let english = Localizer(language: .en).string(words.text.rawValue)
            #expect(russian.contains(kind == .record ? "Причин не отмечать нет" : "Не отмечайте, если"), "\(kind)")
            #expect(english.contains(kind == .record ? "no reason to leave this off" : "Leave this off if"), "\(kind)")
        }
    }

    /// Every obstacle has an advice; what the diagnosis only finds has words of its own.
    @Test func theObstaclesHaveTheirOwnWords() {
        func leftover(_ cause: String, _ reason: ContentLeftover.Reason) -> ContentLeftover {
            ContentLeftover(cause: FindingCode(rawValue: cause), reason: reason, place: .workbook)
        }
        for cause in ["lostCellFormat", "calcChain", "tableName", "sharedFormula", "missingArgument"] {
            #expect(leftover("A-09.\(cause)", .notSupported).words.title != nil, "\(cause)")
        }
        #expect(leftover("A-09.badAddress", .noSavedValue).words.title == .repairCantAddressTitle)
        #expect(leftover("A-09.badAddress", .ambiguous).words.title == nil)
        #expect(leftover("A-09.anything", .unreadable).words.title == .repairCantDamagedTitle)
        #expect(leftover("A-09.lostString", .notLinked).words.title == .repairCantNotLinkedTexts)
        // not that nobody knows what it was
        #expect(leftover("A-09.lostCellFormat", .notLinked).words.title == .repairCantNotLinkedTitle)
        #expect(leftover("A-09.calcChain", .ambiguous).words.title == .repairCantChainUnknownTitle)
    }

    @Test func theRepairIsTheSecondStep() {
        #expect(!SimpleStep.allCases.contains(.repair))
        for steps in [SimpleStep.allCases, SimpleStep.repairCases] {
            #expect(steps.map(\.rawValue) == steps.map(\.rawValue).sorted())
        }
        let russian = SimpleStep.repairCases.map { Localizer(language: .ru).string($0.title.rawValue) }
        #expect(russian == ["Книга", "Починка", "Разрешения", "Копия"])
    }
}
