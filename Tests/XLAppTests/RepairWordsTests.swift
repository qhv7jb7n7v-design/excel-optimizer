import Testing
import XLCore
import XLModules

@testable import XLApp
@testable import xlopt

/// `xlopt repair` and the screen "Repair" say the same: the command finds the texts by the same keys.
@Suite struct RepairWordsTests {
    @Test func theCheckboxes() {
        for kind in ConsentKind.allCases {
            for mode in ContentMode.allCases where RepairWords.hasText(for: kind, mode) {
                let words = kind.words(mode)
                #expect(words.title.rawValue == RepairWords.key(kind, mode) + ".title")
                #expect(words.text.rawValue == RepairWords.key(kind, mode) + ".text")
            }
        }
    }

    @Test func theCausesThatStay() {
        let causes =
            OpeningRule.allCases.map { "A-09.\($0.rawValue)" } + ["A-02.duplicateSheetName", "A-01.other"]
            + ["GSHEET-001.mayNotOpen", "GSHEET-002.unreadableSheet"]
        for cause in causes {
            for reason in ContentLeftover.Reason.allCases {
                let leftover = ContentLeftover(cause: FindingCode(rawValue: cause), reason: reason, place: .workbook)
                let keys = RepairWords.keys(leftover)
                #expect(keys.title == leftover.words.title?.rawValue, "\(cause) \(reason)")
                #expect(keys.advice == leftover.words.advice.rawValue, "\(cause) \(reason)")
            }
        }
    }
}
