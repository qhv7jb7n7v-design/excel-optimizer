import Foundation
import Testing
import XLPackage

@testable import XLCore
@testable import XLModules

// A relationship that calls data a calculation chain, a thumbnail or printer settings: the modules do not offer to
// remove its target (PKG003Tests, META001Tests), and L1 refuses a copy made by a plan that does it all the same.

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

struct ForgedDeletion: Sendable, CustomTestStringConvertible {
    let fixture: String
    let part: String
    let rels: String
    let id: String
    /// nil: the part has no `Override` of its own.
    var hasOverride = true
    var testDescription: String { fixture }
}

@Suite struct RemovedPartTests {
    private static let workbook = "/xl/_rels/workbook.xml.rels"

    static let forged = [
        ForgedDeletion(
            fixture: "PKG-003/neg_calcchain_is_styles.xlsx", part: "/xl/styles.xml", rels: workbook, id: "rId2"),
        ForgedDeletion(
            fixture: "PKG-003/neg_calcchain_content.xlsx", part: "/xl/styles.xml", rels: workbook, id: "rId2"),
        ForgedDeletion(
            fixture: "PKG-003/neg_calcchain_content.xlsb", part: "/xl/calcChain.bin",
            rels: "/xl/_rels/workbook.bin.rels", id: "rId2"),
        ForgedDeletion(
            fixture: "PKG-003/neg_calcchain_untyped.xlsx", part: "/xl/calcChain.xml", rels: workbook, id: "rId2",
            hasOverride: false),
        ForgedDeletion(
            fixture: "PKG-003/pos_calcchain.xlsx", part: "/xl/worksheets/sheet1.xml", rels: workbook, id: "rId1"),
        ForgedDeletion(
            fixture: "META-001/neg_thumbnail_is_strings.xlsx", part: "/xl/sharedStrings.xml", rels: "/_rels/.rels",
            id: "rId4"),
        ForgedDeletion(
            fixture: "META-001/neg_printer_settings_is_strings.xlsx", part: "/xl/sharedStrings.xml",
            rels: "/xl/worksheets/_rels/sheet1.xml.rels", id: "rId1"),
        ForgedDeletion(
            fixture: "META-001/neg_thumbnail_content.xlsx", part: "/xl/sharedStrings.xml", rels: "/_rels/.rels",
            id: "rId4"),
        ForgedDeletion(
            fixture: "META-001/neg_printer_settings_content.xlsx", part: "/xl/sharedStrings.xml",
            rels: "/xl/worksheets/_rels/sheet1.xml.rels", id: "rId1"),
    ]

    @Test(arguments: forged)
    func l1StopsAPlanThatRemovesData(_ deletion: ForgedDeletion) async throws {
        let source = Fixtures.url(deletion.fixture)
        let before = try Data(contentsOf: source)
        let gate = await preflight(source, limits: ReadLimits(), log: SilentLog())
        let part = PartName(rawValue: deletion.part)
        func cut(_ part: PartName, _ selector: ElementSelector) -> PartChange {
            PartChange(
                part: part, action: .edit([XMLEdit(selector: selector, removal: .element, expectedMatches: 1)]))
        }
        var changes = [
            PartChange(part: part, action: .delete),
            cut(PartName(rawValue: deletion.rels), .relationship(id: deletion.id)),
        ]
        if deletion.hasOverride { changes.append(cut(.contentTypes, .contentTypeOverride(part: part))) }
        let offered = OptimizationOpportunity(
            id: OpportunityID(rawValue: "PKG-003"), risk: .low, changeSet: ChangeSet(changes))
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appending(path: "copy.\(source.pathExtension)")
        let plan = try Planner(policy: gate.policy, opportunities: [offered]).plan(selection: [offered.id])
        do {
            _ = try await Executor.execute(
                ExecutionRequest(
                    plan: plan, granted: Set(WriteConfirmation.allCases),
                    destination: .sibling(target, overwrite: false), source: source),
                source: gate, progress: NoExecutionProgress())
            Issue.record("the copy was written")
        } catch ExecutionError.validationFailed(let report) {
            #expect(report.failures.contains(L1Failure(.entrySet, .partNotRemovable, subjects: [.part(part)])))
        }
        #expect(!FileManager.default.fileExists(atPath: target.path))
        #expect(try Data(contentsOf: source) == before)
    }
}
