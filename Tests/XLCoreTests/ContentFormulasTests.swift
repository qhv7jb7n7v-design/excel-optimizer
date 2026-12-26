import Foundation
import Testing

@testable import XLCore

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private let sheet = PartName(rawValue: "/xl/worksheets/sheet1.xml")
private let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
private let id = FixID(.badAddress, 1)

private func at(_ address: String) throws -> CellAddress {
    let found = try #require(Array(address.utf8).withUnsafeBufferPointer { XMLCellAddress($0) })
    return try #require(CellAddress(row: found.row, column: found.column))
}

private func cell(
    _ address: String, _ type: String? = nil, _ value: String? = "1", isLost: Bool = false
) throws -> FormulaCell {
    FormulaCell(try at(address), type: type, value: value, isLostString: isLost)
}

private func planned(_ edits: [ContentEdit]) -> [PlannedContentEdit] {
    edits.map { PlannedContentEdit(site: $0.site, operation: $0.operation, fix: id) }
}

private func patched(_ text: String, _ edits: [ContentEdit]) throws -> String {
    let bytes = Array(text.utf8)
    let list = try ContentCutter.locate(planned(edits), limits: ReadLimits()) { MemoryByteSource(bytes) }
    let source = PatchedSource(MemoryByteSource(bytes), patches: list)
    var result: [UInt8] = []
    var buffer = [UInt8](repeating: 0, count: 1000)
    while true {
        let count = try buffer.withUnsafeMutableBytes { try source.read(into: $0) }
        if count == 0 { return String(decoding: result, as: UTF8.self) }
        result += buffer[..<count]
    }
}

private func document(_ cells: String) -> String {
    "<worksheet xmlns=\"\(main)\"><sheetData><row r=\"1\">\(cells)</row></sheetData></worksheet>"
}

/// What `change` makes of one row of a sheet.
private func row(_ cells: String, _ change: FormulaChange, _ unit: FormulaUnit) throws -> (cells: String, asks: Bool) {
    let result = try #require(FormulaEdits(change, of: unit, in: sheet))
    let text = try patched(document(cells), result.edits)
    let empty = document("|").split(separator: "|")
    return (String(text.dropFirst(empty[0].count).dropLast(empty[1].count)), result.recalculates)
}

@Suite struct ContentFormulasTests {
    // MARK: the table of design 7.1, section 3

    @Test func theSameFormulaKeepsAGoodResult() throws {
        let made = try row(
            "<c r=\"A1\" t=\"str\"><f>Old!B1</f><v>x</v></c>", .respelled("New!B1"),
            .ordinary(try cell("A1", "str", "x")))
        #expect(made == ("<c r=\"A1\" t=\"str\"><f>New!B1</f><v>x</v></c>", false))
        // no result to take away, so nothing to ask for
        let bare = try row("<c r=\"A1\"><f>Old!B1</f></c>", .respelled("New!B1"), .ordinary(try cell("A1", nil, nil)))
        #expect(bare == ("<c r=\"A1\"><f>New!B1</f></c>", false))
    }

    @Test func theSameFormulaLosesABadResult() throws {
        let made = try row(
            "<c r=\"A1\" t=\"n\"><f>Old!B1</f><v>NaN</v></c>", .respelled("New!B1"),
            .ordinary(try cell("A1", "n", "NaN"))
        )
        #expect(made == ("<c r=\"A1\"><f>New!B1</f></c>", true))
    }

    @Test func anotherFormulaTakesItsResultAway() throws {
        // without a type there is no attribute to remove
        let made = try row(
            "<c r=\"A1\" s=\"2\"><f>FLOOR(B1,1,1)</f><v>1</v></c>", .replaced("_xlfn.FLOOR.MATH(B1,1,1)"),
            .ordinary(try cell("A1")))
        #expect(made == ("<c r=\"A1\" s=\"2\"><f>_xlfn.FLOOR.MATH(B1,1,1)</f></c>", true))
        let error = try row(
            "<c r=\"A1\" t=\"e\"><f>X()</f><v>#NAME?</v></c>", .replaced("Y()"),
            .ordinary(try cell("A1", "e", "#NAME?")))
        #expect(error == ("<c r=\"A1\"><f>Y()</f></c>", true))
    }

    @Test func aBadResultGoesAndTheFormulaStays() throws {
        let words = try row(
            "<c r=\"A1\"><f>B1/C1</f><v>NaN</v></c>", .recalculated, .ordinary(try cell("A1", nil, "NaN")))
        #expect(words == ("<c r=\"A1\"><f>B1/C1</f></c>", true))
        // K1
        let lost = try row(
            "<c r=\"A1\" s=\"1\" t=\"s\"><f>B1</f><v>99</v></c>", .recalculated,
            .ordinary(try cell("A1", "s", "99", isLost: true)))
        #expect(lost == ("<c r=\"A1\" s=\"1\"><f>B1</f></c>", true))
        #expect(FormulaEdits(.recalculated, of: .ordinary(try cell("A1")), in: sheet) == nil)
    }

    @Test func aFormulaBecomesItsResult() throws {
        let made = try row(
            "<c r=\"A1\" t=\"str\"><f>$f5a$5</f><v>x</v></c>", .frozen(allowingErrors: false),
            .ordinary(try cell("A1", "str", "x")))
        #expect(made == ("<c r=\"A1\" t=\"str\"><v>x</v></c>", false))
        let refused = [
            try cell("A1", nil, nil), try cell("A1", nil, ""), try cell("A1", "n", " -INF\n"),
            try cell("A1", "s", "9", isLost: true), try cell("A1", "e", "#N/A"),
        ]
        for cell in refused {
            #expect(FormulaEdits(.frozen(allowingErrors: false), of: .ordinary(cell), in: sheet) == nil, "\(cell)")
        }
        #expect(FormulaEdits(.frozen(allowingErrors: true), of: .ordinary(refused[4]), in: sheet)?.edits.count == 1)
    }

    @Test func aGroupIsCorrectedInItsMaster() throws {
        let cells = { (formula: String, first: String, second: String) in
            "<c r=\"A1\"><f t=\"shared\" ref=\"A1:B1\" si=\"0\">\(formula)</f>\(first)</c>"
                + "<c r=\"B1\"><f t=\"shared\" si=\"0\"/>\(second)</c>"
        }
        let source = cells("Old!C1", "<v>1</v>", "<v>NaN</v>")
        let group = FormulaUnit.shared(master: try cell("A1"), others: [try cell("B1", nil, "NaN")])
        #expect(try row(source, .respelled("New!C1"), group) == (cells("New!C1", "<v>1</v>", ""), true))
        #expect(try row(source, .replaced("D1"), group) == (cells("D1", "", ""), true))
        // all of them become values, or none
        #expect(FormulaEdits(.frozen(allowingErrors: true), of: group, in: sheet) == nil)
        let good = FormulaUnit.shared(master: try cell("A1"), others: [try cell("B1", nil, "2")])
        #expect(
            try row(cells("C1", "<v>1</v>", "<v>2</v>"), .frozen(allowingErrors: false), good)
                == ("<c r=\"A1\"><v>1</v></c><c r=\"B1\"><v>2</v></c>", false))
    }

    @Test func anArrayIsCorrectedAsAWhole() throws {
        let source = "<c r=\"A1\"><f t=\"array\" ref=\"A1:B1\">C1:D1</f><v>1</v></c><c r=\"B1\"><v>2</v></c>"
        let array = FormulaUnit.array(try cell("A1"))
        #expect(
            try row(source, .replaced("E1:F1"), array)
                == ("<c r=\"A1\"><f t=\"array\" ref=\"A1:B1\">E1:F1</f></c><c r=\"B1\"><v>2</v></c>", true))
        #expect(
            try row(source, .frozen(allowingErrors: false), array)
                == ("<c r=\"A1\"><v>1</v></c><c r=\"B1\"><v>2</v></c>", false))
    }

    @Test func anEmptyFormulaIsNone() throws {
        #expect(FormulaEdits(.respelled(""), of: .ordinary(try cell("A1")), in: sheet) == nil)
        #expect(FormulaEdits(.replaced(""), of: .ordinary(try cell("A1")), in: sheet) == nil)
    }

    // MARK: the check of a list

    private static let groups = document(
        "<c r=\"A1\"><f t=\"shared\" ref=\"A1:C1\" si=\"0\">E1</f><v>1</v></c><c r=\"B1\"><f t=\"shared\" si=\"0\"/></c>"
            + "<c><f t=\"shared\" si=\"0\"/><v>1</v></c><c r=\"D1\"><f t=\"dataTable\" ref=\"D1:D2\" r1=\"A1\"/></c>"
            + "<c r=\"E1\"><f t=\"shared\" ref=\"E1\" si=\"1\">A1</f></c>")

    private func plan(_ edits: [(String, CellField, ContentOperation)]) async throws -> ContentPlan {
        let edits = try edits.map { ContentEdit(part: sheet, site: .cell(try at($0.0), $0.1), operation: $0.2) }
        return try await plan(edits)
    }

    private func plan(_ edits: [ContentEdit], in text: String = Self.groups) async throws -> ContentPlan {
        let fix = ContentFix(id: id, place: .workbook, loss: .formula, recalculates: true, edits: edits)
        return try await withFile(zip(smallWorkbook(sheet: text)), extension: "xlsx") {
            let source = await preflight($0, limits: ReadLimits(), log: SilentLog())
            return try ContentPlanner(source).plan(ContentProposal(fixes: [fix]), mode: .repair)
        }
    }

    @Test func aGroupIsNotTornApart() async throws {
        let refused: [[(String, CellField, ContentOperation)]] = [
            [("A1", .formula, .remove)], [("A1", .content, .remove)], [("A1", .content, .setInlineString("a"))],
            [("A1", .formula, .setFormula("1"))],
            [("A1", .formula, .remove), ("B1", .formula, .remove)],  // C1 was forgotten
            [("B1", .formula, .setText("1"))],  // it has no text of its own
            [("D1", .formula, .remove)], [("D1", .formula, .setText("1"))], [("D1", .content, .remove)],
        ]
        for (index, edits) in refused.enumerated() {
            await #expect(throws: ContentError.invalidFix(id, .unfitOperation), "\(index)") { try await plan(edits) }
        }
        let master = ContentSite.node([NodeStep("sheetData", 0), NodeStep("row", 0), NodeStep("c", 0)])
        await #expect(throws: ContentError.invalidFix(id, .unfitOperation)) {
            try await plan([ContentEdit(part: sheet, site: master, operation: .remove)])
        }
        let fine: [[(String, CellField, ContentOperation)]] = [
            ["A1", "B1", "C1"].map { ($0, .formula, .remove) },
            ["A1", "B1", "C1"].map { ($0, .formula, .setFormula("1")) },
            [("A1", .formula, .setText("1"))], [("A1", .value, .remove)], [("B1", .formula, .remove)],
            [("E1", .formula, .remove)],
        ]
        for (index, edits) in fine.enumerated() {
            await #expect(throws: Never.self, "\(index)") { try await plan(edits) }
        }
        // the whole group goes with its rows
        let rows = ContentEdit(part: sheet, site: .node([NodeStep("sheetData", 0)]), operation: .remove)
        let text = document(
            "<c r=\"A1\"><f t=\"shared\" ref=\"A1:B1\" si=\"0\">1</f></c><c><f t=\"shared\" si=\"0\"/></c>")
        #expect(try await plan([rows], in: text).parts.map(\.part).contains(sheet))
        await #expect(throws: ContentError.invalidFix(id, .unfitOperation)) { try await plan([rows]) }
    }
}
