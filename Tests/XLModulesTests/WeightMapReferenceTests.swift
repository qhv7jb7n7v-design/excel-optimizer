import Foundation
import Testing

@testable import XLModules

// The rows of `Tests/Fixtures/A-01/expected.json` against the models (design 1.6 §2.2).

private let rows: [String: JSONValue] = (try? expectations("A-01")) ?? [:]

private let knownKeys: Set<String> = [
    "balanced", "bypassFormatGate", "categories", "findings", "formatVerdict", "orphans", "shared", "sheetNames",
    "sheetNamesFromWorkbook", "sheetNotOwns", "sheetOwns", "unaccounted",
]

@Suite struct WeightMapReferenceTests {
    @Test func theTableIsRead() {
        #expect(rows.count == 25)
    }

    @Test(arguments: rows.keys.sorted())
    func theReferenceRowHolds(name: String) async throws {
        let row = try #require(rows[name]?.object)
        #expect(Set(row.keys).subtracting(knownKeys).isEmpty, "a claim without a mapping")

        let analyzed = try await analyze(Fixtures.url("A-01/\(name)"), with: WeightMapAnalyzer())
        let gateCodes = Set(analyzed.gate.findings.map(\.code.rawValue))
        if let verdict = row["formatVerdict"]?.string {
            #expect(analyzed.output == nil)
            #expect(analyzed.gate.context == nil)
            #expect(analyzed.gate.policy.displayVerdict.rawValue == verdict)
            #expect(gateCodes.contains("F-01.formatRejected"))
            return
        }
        let context = try #require(analyzed.gate.context)
        let output = try #require(analyzed.output)
        let report = output.report
        let parts = Dictionary(uniqueKeysWithValues: report.parts.map { ($0.name.rawValue, $0) })

        // every fixture, whatever its row says
        #expect(report.fileSize == context.index.fileSize)
        #expect(report.categoryTableVersion == 4)
        #expect(report.parts.count == context.index.parts.count)
        #expect(report.categories.map(\.category) == report.categories.map(\.category).sorted())

        if let balanced = row["balanced"]?.bool {
            #expect((report.categories.reduce(0) { $0 + $1.footprint } == report.fileSize) == balanced)
        }
        if let findings = row["findings"]?.strings {
            // unaccounted bytes are the finding of Preflight; the others repeat per part, the reference lists codes
            let expected = Set(findings)
            #expect(Set(findingNames(output.findings, of: "A-01")) == expected.subtracting(["unaccountedBytes"]))
            #expect(gateCodes.contains("F-02.unaccountedBytes") == expected.contains("unaccountedBytes"))
        }
        for (part, category) in row["categories"]?.object ?? [:] {
            #expect(parts[part]?.category.rawValue == category.string, "\(part)")
        }
        if let shared = row["shared"]?.strings {
            #expect(report.sharedBetweenSheets.map(\.rawValue) == shared)
        }
        for orphan in row["orphans"]?.strings ?? [] {
            #expect(parts[orphan]?.isOrphan == true, "\(orphan)")
        }
        if let unaccounted = row["unaccounted"]?.int {
            #expect(report.unaccounted.reduce(0) { $0 + $1.length } == Int64(unaccounted))
            #expect(report.categories.first { $0.category == .unaccounted }?.footprint == Int64(unaccounted))
        }

        // the reference names a sheet after its part when the workbook gives no name
        let owned = Dictionary(
            report.sheets.map { sheet -> (String, [String]) in
                var label = String(sheet.part.rawValue.split(separator: "/").last ?? "")
                if case .value(let text) = sheet.name { label = text.value }
                return (label, sheet.ownedParts.map(\.rawValue))
            }, uniquingKeysWith: { first, _ in first })
        for (sheet, expected) in row["sheetOwns"]?.object ?? [:] {
            for part in expected.strings ?? [] {
                #expect(owned[sheet]?.contains(part) == true, "\(sheet) does not own \(part)")
            }
        }
        for (sheet, excluded) in row["sheetNotOwns"]?.object ?? [:] {
            for part in excluded.strings ?? [] {
                #expect(owned[sheet]?.contains(part) == false, "\(sheet) wrongly owns \(part)")
            }
        }
        if let fromWorkbook = row["sheetNamesFromWorkbook"]?.bool {
            #expect((context.sheets.source != .partNamesOnly) == fromWorkbook)
            #expect(
                report.sheets.allSatisfy { sheet in
                    if case .value = sheet.name { fromWorkbook } else { !fromWorkbook }
                })
        }
        if let names = row["sheetNames"]?.object {
            let got = Dictionary(
                uniqueKeysWithValues: report.sheets.compactMap { sheet -> (String, JSONValue)? in
                    if case .value(let text) = sheet.name { (sheet.part.rawValue, .string(text.value)) } else { nil }
                })
            #expect(got == names)
        }
    }
}
