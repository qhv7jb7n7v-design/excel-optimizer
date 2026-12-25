import Foundation
import Testing
import XLCore

@testable import XLApp
@testable import XLReport

@Suite struct SimpleTypesTests {
    private static let keys = UIKey.allCases.filter { $0.rawValue.hasPrefix("ui.simple.") }

    private static func words(_ language: ReportLanguage) -> [(key: String, text: String)] {
        let table = language == .ru ? GeneratedStrings.ru : GeneratedStrings.en
        return keys.flatMap { key -> [(key: String, text: String)] in
            switch table[key.rawValue] {
            case .text(let text): [(key.rawValue, text)]
            case .plural(let forms): forms.values.map { (key.rawValue, $0) }
            case nil: []
            }
        }
    }

    /// Design 6.1, section 3: the simple view speaks without the words of the format, codes and "risk".
    @Test(arguments: ReportLanguage.allCases)
    func theWordsAreThoseOfAReaderOfExcel(language: ReportLanguage) throws {
        let words = Self.words(language)
        #expect(words.count >= Self.keys.count)
        for (key, text) in words {
            for word in ["риск", "risk", "пакет", "package", "calcChain", "операци", "operation", "SheetSlim"] {
                // the one place that says whose fault it is
                if word == "SheetSlim", key == UIKey.simpleCopyFailedCheck.rawValue { continue }
                #expect(!text.localizedCaseInsensitiveContains(word), "\(key): \(word)")
            }
            #expect(text.firstMatch(of: try Regex("[A-Z]+-[0-9]{3}")) == nil, "\(key)")
        }
    }

    @Test func theStepsHaveTheNamesOfTheHelp() {
        let english = SimpleStep.allCases.map { Localizer(language: .en).string($0.title.rawValue) }
        let russian = SimpleStep.allCases.map { Localizer(language: .ru).string($0.title.rawValue) }

        #expect(english == ["Workbook", "Findings", "Permissions", "Copy"])
        #expect(russian == ["Книга", "Что нашли", "Разрешения", "Копия"])
    }

    /// The step "Permissions" is there only for a question; the signature is one.
    @Test func permissionsNeedAQuestion() {
        func plan(_ questions: [SimpleQuestion]) -> SimplePlan {
            SimplePlan(
                automatic: [OpportunityID(rawValue: "PKG-001")], questions: questions, advancedOnly: [],
                advancedOnlyBytes: 0)
        }
        let signature = SimpleQuestion(
            id: "signature", kind: .signature, opportunities: [], grants: [.signedPackage], savedBytes: nil,
            isRequired: true, fixesOpening: false)

        #expect(!plan([]).needsPermissions)
        #expect(plan([signature]).needsPermissions)
    }
}
