import Foundation
import Testing

@testable import XLCore
@testable import XLPackage

// The operations a difference of L2 may come from (О-5): a hint made after the check, which decides nothing.

private func id(_ name: String) -> OpportunityID { OpportunityID(rawValue: name) }

private let sheet1 = PartName(rawValue: "/xl/worksheets/sheet1.xml")
private let sheet2 = PartName(rawValue: "/xl/worksheets/sheet2.xml")
private let sheet3 = PartName(rawValue: "/xl/worksheets/sheet3.xml")
private let workbook = PartName(rawValue: "/xl/workbook.xml")
private let styles = PartName(rawValue: "/xl/styles.xml")
private let chart = PartName(rawValue: "/xl/charts/chart1.xml")

/// Only who changed what matters here, not how.
private func plan(_ changes: [(PartName, [String])]) -> ExecutionPlan {
    ExecutionPlan(
        selected: Set(changes.flatMap(\.1)).sorted().map(id),
        changes: changes.map { part, names in
            PlannedChange(
                part: part, action: .edit([]),
                contributions: names.map {
                    Contribution(opportunity: id($0), action: $0 == "PKG-001" ? .recompressIfSmaller : .edit([]))
                })
        }, scope: .full, requiredConfirmations: [])
}

private let everything = plan([
    (sheet1, ["LINK-001", "PKG-001", "RANGE-001", "RANGE-003"]), (sheet2, ["PKG-001", "RANGE-002"]),
    (sheet3, ["LINK-001"]), (workbook, ["LINK-001", "NAME-001.broken", "NAME-001.external"]),
    (styles, ["PKG-001", "STYLE-002", "STYLE-003"]), (chart, ["PKG-001"]),
])

@Suite struct L2SuspectsTests {
    @Test(
        arguments: [
            (chart, .definedNames, ["NAME-001.broken", "NAME-001.external"]),
            (sheet2, .definedNames, ["NAME-001.broken", "NAME-001.external"]),
            (workbook, .externalLinks, ["LINK-001"]), (chart, .linkTargets, ["LINK-001"]),
            (styles, .styles, ["STYLE-002", "STYLE-003"]), (styles, .counts, ["STYLE-002", "STYLE-003"]),
            (sheet1, .boundary, ["RANGE-001", "RANGE-003"]), (sheet1, .formatRules, ["RANGE-001", "RANGE-003"]),
            (sheet1, .content, ["LINK-001", "RANGE-001", "RANGE-003"]), (sheet2, .content, ["RANGE-002"]),
            (sheet2, .visibleStyle, ["RANGE-002"]), (sheet3, .undeclaredChange, ["LINK-001"]),
            (chart, .content, []), (sheet1, .unreadable, []),
        ] as [(PartName, L2Check, [String])])
    func thePartAndTheCheckNameTheOperation(_ part: PartName, _ check: L2Check, _ expected: [String]) {
        let found = L2Suspects.find(for: [L2Difference(part: part, check: check)], in: everything)
        #expect(found == expected.map(id))
        // the part of the archive may be spelled otherwise
        let upper = L2Difference(part: PartName(rawValue: part.rawValue.uppercased()), check: check)
        #expect(L2Suspects.find(for: [upper], in: everything) == expected.map(id))
    }

    @Test func compressionIsNeverNamedAndNothingUnreadableNamesAnybody() {
        for check in L2Check.allCases {
            for part in [sheet1, sheet2, sheet3, workbook, styles, chart] {
                let one = L2Difference(part: part, check: check)
                #expect(!L2Suspects.find(for: [one], in: everything).contains(id("PKG-001")))
                let unread = L2Difference(part: chart, check: .unreadable)
                #expect(L2Suspects.find(for: [one, unread], in: everything).isEmpty)
            }
        }
    }

    /// An operation that was selected and changed nothing is not named.
    @Test func onlyWhoChangedSomethingIsNamed() {
        let names = plan([(workbook, ["NAME-001.broken"]), (sheet1, ["PKG-001"])])
        let difference = L2Difference(part: sheet1, check: .linkTargets)
        #expect(L2Suspects.find(for: [difference], in: names).isEmpty)
    }

    /// Only the first hundred differences are listed; one past them counts too.
    @Test func theCutListHidesNoSuspect() {
        let rows = (1...150).map { L2Difference(part: sheet1, check: .boundary, row: $0) }
        let last = L2Difference(part: sheet2, check: .boundary)
        let report = L2Report(sheetsChecked: 2, differences: rows + [last], plan: everything)
        #expect(!report.differences.contains(last))
        #expect(report.suspects == ["RANGE-001", "RANGE-002", "RANGE-003"].map(id))
        let unread = L2Difference(part: sheet3, check: .unreadable)
        #expect(L2Report(sheetsChecked: 2, differences: rows + [unread], plan: everything).suspects.isEmpty)
    }

    /// Whether the copy is refused does not depend on the hint, in either direction.
    @Test func theHintDecidesNothing() throws {
        let difference = L2Difference(part: chart, check: .content)
        #expect(!L2Report(sheetsChecked: 1, differences: [difference], plan: everything).passed)
        #expect(!L2Report(sheetsChecked: 1, differences: [difference]).passed)
        let named = L2Report(sheetsChecked: 1, differences: [], suspects: [id("RANGE-001")])
        #expect(named.passed)

        let report = L2Report(
            sheetsChecked: 1, differences: [L2Difference(part: sheet2, check: .content)], plan: everything)
        #expect(try JSONDecoder().decode(L2Report.self, from: JSONEncoder().encode(report)) == report)
        let old = #"{"sheetsChecked":1,"partsChecked":0,"differences":[],"differenceCount":0}"#
        #expect(try JSONDecoder().decode(L2Report.self, from: Data(old.utf8)).suspects.isEmpty)
    }
}
