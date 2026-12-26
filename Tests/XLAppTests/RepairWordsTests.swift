import Testing
import XLCore
import XLModules

@testable import XLApp
@testable import xlopt

/// `xlopt repair` and the screen "Repair" say the same: the command finds the texts by the same keys.
@Suite struct RepairWordsTests {
    @Test func theCheckboxes() {
        for kind in ConsentKind.allCases {
            #expect(RepairWords.hasText(for: kind) == (kind.words != nil), "\(kind.rawValue)")
            guard let words = kind.words else { continue }
            #expect(words.title.rawValue == RepairWords.key(kind) + ".title")
            #expect(words.text.rawValue == RepairWords.key(kind) + ".text")
        }
    }

    @Test func theCausesThatStay() {
        let causes = OpeningRule.allCases.map { "A-09.\($0.rawValue)" } + ["A-02.duplicateSheetName", "A-01.other"]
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
