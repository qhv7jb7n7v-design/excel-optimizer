import Testing
import XLCore
import XLPackage

@testable import XLReport

/// The findings of an optimization report come from several places (the check, the optimizers, the reasons taken
/// from A-05): `xlopt` and the export of the app both hand them over unfiltered.
@Suite struct OptimizationReportFindingsTests {
    private func finding(_ code: String, _ sheet: String?, arguments: [TextArgument] = []) throws -> Finding {
        let subjects: [ObjectRef] = try sheet.map { [.sheet(.part(try #require(PartName(rawValue: $0))))] } ?? []
        return Finding(
            code: FindingCode(rawValue: code), severity: .warning,
            message: LocalizedText(key: "finding.\(code)", arguments: arguments), subjects: subjects)
    }

    private func report(_ findings: [Finding]) -> OptimizationReport {
        OptimizationReport(
            xloptVersion: "0", outcome: .dryRun, format: FormatInfo(verdict: .spreadsheet),
            policy: OptimizationPolicyEntry(
                verdict: .supported, writeScope: .full, writeBlockers: [], confirmationsRequired: [],
                confirmationsGranted: []),
            selected: [], opportunities: [], sizes: nil, sourceSHA256: nil, l1: nil, codecs: nil, parts: [],
            findings: findings)
    }

    @Test func theSameFindingFromTwoPlacesStandsOnce() throws {
        let workbook = try finding("RANGE-001.limitExceeded", nil)
        let part = try finding("A-05.partUnreadable", "/xl/styles.xml", arguments: [.literal("malformed")])
        #expect(report([workbook, part, workbook, part]).findings == [part, workbook])
    }

    @Test func otherSheetsAndOtherArgumentsStayApart() throws {
        let findings = [
            try finding("RANGE-003.limitExceeded", "/xl/worksheets/sheet1.xml", arguments: [.literal("rules")]),
            try finding("RANGE-003.limitExceeded", "/xl/worksheets/sheet2.xml", arguments: [.literal("rules")]),
            try finding("RANGE-003.limitExceeded", "/xl/worksheets/sheet1.xml", arguments: [.literal("areas")]),
        ]
        #expect(report(findings + findings).findings.count == 3)
    }
}
