import Foundation
import Testing

@testable import XLCore

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private let main = "http://schemas.openxmlformats.org/"
private let office = main + "officeDocument/2006/relationships/"
private let sheetML = "application/vnd.openxmlformats-officedocument.spreadsheetml."
private let sheet = PartName(rawValue: "/xl/worksheets/sheet1.xml")
private let workbook = PartName(rawValue: "/xl/workbook.xml")
private let workbookRels = PartName(rawValue: "/xl/_rels/workbook.xml.rels")
private let chain = PartName(rawValue: "/xl/calcChain.xml")
private let fullCalculation = XMLName(nil, "fullCalcOnLoad")

/// B1 and B2 have formulas, B2 without addresses in the row and the cell; A1 has none.
private let sheetText =
    "<worksheet xmlns=\"\(main)spreadsheetml/2006/main\"><sheetData>"
    + "<row r=\"1\"><c r=\"A1\"><v>5</v></c><c r=\"B1\"><f>A1*2</f><v>10</v></c></row>"
    + "<row><c><v>1</v></c><c><f>B1</f><v>10</v></c></row></sheetData></worksheet>"

/// A workbook with a chain, to be damaged by the arguments.
private struct Book {
    var tail = ""  // of `workbook`, after `sheets`
    var chainText: String? = "<calcChain xmlns=\"\(main)spreadsheetml/2006/main\"><c r=\"B1\" i=\"1\"/></calcChain>"
    var chainDeclared = true
    var chainRelated = true
    var relationships = ""
    /// Of the root of the list of the workbook.
    var relationshipsNamespace = "\(main)package/2006/relationships"
    var strict = false
    var fileExtension = "xlsx"

    func parts() -> [PackagePart] {
        func document(_ element: String, _ namespace: String, _ body: String) -> String {
            "<\(element) xmlns=\"\(main)package/2006/\(namespace)\">\(body)</\(element)>"
        }
        func relation(_ id: String, _ type: String, _ target: String) -> String {
            "<Relationship Id=\"\(id)\" Type=\"\(office)\(type)\" Target=\"\(target)\"/>"
        }
        let types =
            "<Default Extension=\"xml\" ContentType=\"application/xml\"/><Default Extension=\"rels\" "
            + "ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/>"
            + "<Override PartName=\"/xl/workbook.xml\" ContentType=\"\(sheetML)sheet.main+xml\"/>"
            + (chainDeclared
                ? "<Override PartName=\"/xl/calcChain.xml\" ContentType=\"\(sheetML)calcChain+xml\"/>" : "")
            + "<Override PartName=\"/xl/worksheets/sheet1.xml\" ContentType=\"\(sheetML)worksheet+xml\"/>"
        var parts = [
            PackagePart("[Content_Types].xml", document("Types", "content-types", types)),
            PackagePart(
                "_rels/.rels",
                document("Relationships", "relationships", relation("r1", "officeDocument", "xl/workbook.xml"))),
            PackagePart(
                "xl/workbook.xml",
                "<workbook xmlns=\"\(main)spreadsheetml/2006/main\" xmlns:r=\"\(office.dropLast())\">"
                    + "<sheets><sheet name=\"S\" sheetId=\"1\" r:id=\"r1\"/></sheets>\(tail)</workbook>"),
            PackagePart(
                "xl/_rels/workbook.xml.rels",
                document(
                    "Relationships", "relationships",
                    relation("r1", "worksheet", "worksheets/sheet1.xml") + relationships
                        + (chainRelated ? relation("r9", "calcChain", "calcChain.xml") : "")
                )
                .replacing("\(main)package/2006/relationships", with: relationshipsNamespace)),
            PackagePart("xl/worksheets/sheet1.xml", sheetText),
        ]
        if let chainText { parts.append(PackagePart("xl/calcChain.xml", chainText)) }
        if strict {
            for index in parts.indices {
                let text = String(decoding: parts[index].data, as: UTF8.self)
                    .replacingOccurrences(of: office, with: "http://purl.oclc.org/ooxml/officeDocument/relationships/")
                    .replacingOccurrences(
                        of: "\(main)spreadsheetml/2006/main", with: "http://purl.oclc.org/ooxml/spreadsheetml/main")
                parts[index].data = Array(text.utf8)
            }
        }
        return parts
    }

    func plan(_ fixes: [ContentFix], mode: ContentMode = .repair) async throws -> ContentPlan {
        try await plan(ContentProposal(fixes: fixes), mode: mode)
    }

    func plan(_ proposal: ContentProposal, mode: ContentMode = .repair) async throws -> ContentPlan {
        try await withFile(zip(parts()), extension: fileExtension) {
            let source = await preflight($0, limits: ReadLimits(), log: SilentLog())
            return try ContentPlanner(source).plan(proposal, mode: mode)
        }
    }
}

private func cell(_ row: Int, _ column: Int, _ field: CellField) throws -> ContentSite {
    .cell(try #require(CellAddress(row: row, column: column)), field)
}

private func node(_ steps: (String, Int)...) -> ContentSite { .node(steps.map { NodeStep($0.0, $0.1) }) }

private func edit(_ site: ContentSite, _ operation: ContentOperation, in part: PartName = sheet) -> ContentEdit {
    ContentEdit(part: part, site: site, operation: operation)
}

private func fix(
    _ ordinal: Int, _ edits: [ContentEdit], kind: FixKind = .badAddress, loss: ContentLoss = .formula,
    recalculates: Bool = false
) -> ContentFix {
    ContentFix(id: FixID(kind, ordinal), place: .workbook, loss: loss, recalculates: recalculates, edits: edits)
}

private func problem(_ ordinal: Int, _ problem: ContentError.FixProblem) -> ContentError {
    .invalidFix(FixID(.badAddress, ordinal), problem)
}

struct ContentPlannerTests {
    // MARK: one place, one edit

    @Test func editsStandInTheOrderOfTheSheetAndKnowTheirFix() async throws {
        let first = fix(
            1,
            [
                edit(try cell(2, 1, .value), .setText("1")), edit(try cell(1, 2, .value), .setText("2")),
                edit(node(("sheetData", 0), ("row", 1)), .setAttribute(XMLName(nil, "ht"), nil)),
            ])
        let second = fix(2, [edit(node(("sheetData", 0)), .reorder([1, 0]))])
        let plan = try await Book().plan([first, second])
        #expect(plan.fixes == [first.id, second.id])
        #expect(plan.parts.map(\.part) == [sheet])
        #expect(plan.parts.first?.edits.map(\.fix) == [second.id, first.id, first.id, first.id])
        #expect(
            plan.parts.first?.edits.map(\.site) == [
                node(("sheetData", 0)), node(("sheetData", 0), ("row", 1)), try cell(1, 2, .value),
                try cell(2, 1, .value),
            ])
        #expect(plan.removedParts.isEmpty && !plan.asksToRecalculate)
    }

    @Test func twoEditsOfOnePlaceNameTheLaterFix() async throws {
        let row = node(("sheetData", 0), ("row", 0))
        let height = XMLName(nil, "ht")
        let element = try #require(SmallElement(XMLName(.spreadsheetML, "c")))
        let pairs: [(ContentEdit, ContentEdit)] = [
            (edit(try cell(1, 1, .value), .setText("1")), edit(try cell(1, 1, .value), .setText("1"))),
            (edit(try cell(1, 1, .content), .remove), edit(try cell(1, 1, .value), .setText("1"))),
            (edit(try cell(1, 1, .type), .remove), edit(try cell(1, 1, .content), .setInlineString("a"))),
            (edit(row, .setAttribute(height, "1")), edit(row, .setAttribute(height, "2"))),
            (edit(row, .setAttribute(height, "1")), edit(row, .remove)),
            (edit(row, .remove), edit(row, .remove)),
            (edit(row, .setText("")), edit(row, .insert(element, before: 0))),
            (edit(row, .insert(element, before: 0)), edit(row, .reorder([1, 0]))),
            (edit(row, .setNamespace("urn:a")), edit(row, .setAttribute(height, "1"))),
            // below an element that goes
            (edit(row, .remove), edit(node(("sheetData", 0), ("row", 0), ("c", 1)), .setText("a"))),
            // one element under two names
            (edit(row, .setAttribute(height, "1")), edit(node(("sheetData", 0), ("c", 0)), .reorder([0]))),
        ]
        for (index, pair) in pairs.enumerated() {
            await #expect(throws: problem(2, .sameSite), "\(index)") {
                try await Book().plan([fix(1, [pair.0]), fix(2, [pair.1])])
            }
        }
        // one fix is held to the same
        await #expect(throws: problem(7, .sameSite)) {
            try await Book().plan([fix(7, [pairs[0].0, pairs[0].1])])
        }
    }

    @Test func differentEditsOfOneElementGoTogether() async throws {
        let row = node(("sheetData", 0), ("row", 0))
        let one = try #require(SmallElement(XMLName(.spreadsheetML, "c"), text: "1"))
        let two = try #require(SmallElement(XMLName(.spreadsheetML, "c"), text: "2"))
        let edits = [
            edit(row, .insert(one, before: 1)), edit(row, .insert(two, before: 1)),
            edit(row, .setAttribute(XMLName(nil, "ht"), "1")), edit(row, .setAttribute(XMLName(nil, "s"), nil)),
            // a child of it goes, and the next one stays open
            edit(node(("sheetData", 0), ("row", 0), ("c", 0)), .remove),
            edit(node(("sheetData", 0), ("row", 0), ("c", 1)), .setAttribute(XMLName(nil, "s"), "0")),
            edit(try cell(2, 1, .value), .setText("1")), edit(try cell(2, 1, .type), .setText("e")),
        ]
        let plan = try await Book().plan([fix(1, edits)])
        #expect(plan.parts.first?.edits.map(\.operation) == edits.map(\.operation))
        // only the element itself changes its namespace
        let nested = [
            edit(row, .setNamespace("urn:a")),
            edit(node(("sheetData", 0), ("row", 0), ("c", 0)), .setNamespace("urn:a")),
        ]
        #expect(try await Book().plan([fix(1, nested)]).parts.first?.edits.count == 2)
    }

    @Test func anOperationHasToGoWithItsSite() async throws {
        let formula = try cell(1, 2, .formula)
        let root = node()
        let unknown = XMLName(.other(3), "a")
        let unfit = [
            edit(formula, .setFormula("")), edit(formula, .setText("")), edit(formula, .setInlineString("a")),
            edit(try cell(1, 1, .value), .setFormula("A2")), edit(try cell(1, 1, .value), .setInlineString("a")),
            edit(try cell(1, 1, .content), .setText("a")), edit(try cell(1, 1, .type), .setNamespace("a")),
            edit(root, .remove), edit(root, .setFormula("A1")), edit(root, .reorder([0, 0])),
            edit(root, .reorder([1])), edit(root, .reorder([])), edit(root, .setNamespace("")),
            edit(node(("a", -1)), .remove), edit(root, .setAttribute(unknown, "1")),
            edit(root, .insert(try #require(SmallElement(unknown)), before: 0)),
            edit(root, .insert(try #require(SmallElement(XMLName(.spreadsheetML, "a"))), before: -1)),
        ]
        for (index, edit) in unfit.enumerated() {
            await #expect(throws: problem(1, .unfitOperation), "\(index)") { try await Book().plan([fix(1, [edit])]) }
        }
        await #expect(throws: problem(1, .unfitOperation)) { try await Book().plan([fix(1, [])]) }
        let stranger = edit(root, .setText("a"), in: PartName(rawValue: "/xl/new.xml"))
        await #expect(throws: problem(1, .sourceDiffers)) { try await Book().plan([fix(1, [stranger])]) }
    }

    @Test func aPartIsNamedAsInTheSource() async throws {
        let shouted = PartName(rawValue: "/XL/Worksheets/SHEET1.xml")
        let value = try cell(1, 1, .value)
        let plan = try await Book().plan([fix(1, [edit(value, .setText("1"), in: shouted)])])
        #expect(plan.parts.map(\.part) == [sheet])
        await #expect(throws: problem(2, .sameSite)) {
            try await Book().plan([
                fix(1, [edit(value, .setText("1"), in: shouted)]), fix(2, [edit(value, .setText("1"))]),
            ])
        }
    }

    // MARK: the whole list

    @Test func aListIsRefusedAsAWhole() async throws {
        let good = fix(1, [edit(try cell(1, 1, .value), .setText("1"))])
        await #expect(throws: ContentError.nothingToFix) { try await Book().plan([]) }
        await #expect(throws: problem(1, .repeatedID)) { try await Book().plan([good, good]) }
        await #expect(throws: problem(1, .wrongMode)) { try await Book().plan([good], mode: .adapt) }
        let heavy = fix(1, good.edits, loss: .data)
        await #expect(throws: problem(1, .lossNotShown)) { try await Book().plan([heavy]) }
        let left = ContentLeftover(
            cause: FindingCode(rawValue: "A-09.badAddress"), reason: .noSavedValue, place: .workbook)
        for fixes in [[], [good]] {
            await #expect(throws: ContentError.notRepairable([left])) {
                try await Book().plan(ContentProposal(fixes: fixes, leftovers: [left]))
            }
        }
        let many = fix(1, Array(repeating: good.edits[0], count: ContentEdit.maximumCount + 1))
        await #expect(throws: ContentError.tooManyEdits(ContentEdit.maximumCount + 1)) {
            try await Book().plan([many])
        }
    }

    @Test func manyEditsAreOrdered() async throws {
        var edits: [ContentEdit] = []
        for number in (0..<50_000).reversed() {
            edits.append(edit(try cell(number / 10 + 1, number % 10 + 1, .value), .setText("1")))
        }
        let plan = try await Book().plan([fix(1, edits)])
        #expect(plan.parts.first?.edits.map(\.site) == edits.reversed().map(\.site))
    }

    @Test func everyCheckboxAndConfirmationIsNeeded() throws {
        let fixes = [fix(1, []), fix(1, [], kind: .emptyName, loss: .alreadyLost)]
        let plan = ContentPlan(
            fixes: fixes.map(\.id), parts: [], removedParts: [], asksToRecalculate: false,
            consents: try ContentConsent.group(fixes), requiredConfirmations: [.signedPackage])
        #expect(throws: ContentError.consentMissing([.lost])) {
            try ContentPlanner.authorize(plan, accepted: [.address], granted: [.signedPackage])
        }
        #expect(throws: ContentError.confirmationMissing([.signedPackage])) {
            try ContentPlanner.authorize(plan, accepted: [.address, .lost], granted: [])
        }
        #expect(throws: Never.self) {
            try ContentPlanner.authorize(plan, accepted: [.address, .lost], granted: [.signedPackage])
        }
    }

    // MARK: recalculation

    private static let recalculated = fix(
        1, [ContentEdit(part: sheet, site: .cell(b1, .value), operation: .remove)], kind: .notNumberFormula,
        loss: .none, recalculates: true)
    private static var b1: CellAddress {
        guard let address = CellAddress(row: 1, column: 2) else { preconditionFailure("B1") }
        return address
    }

    @Test func aRemovedResultAsksForRecalculation() async throws {
        let element = try #require(
            SmallElement(XMLName(.spreadsheetML, "calcPr"), [.init(fullCalculation, "1")]))
        let cases: [(String, ContentSite, ContentOperation)] = [
            ("", node(), .insert(element, before: 1)),
            ("<definedNames/>", node(), .insert(element, before: 2)),
            ("<definedNames/><pivotCaches/><extLst/>", node(), .insert(element, before: 2)),
            ("<definedNames/><calcPr calcId=\"1\"/>", node(("calcPr", 2)), .setAttribute(fullCalculation, "1")),
            ("<calcPr fullCalcOnLoad=\"0\"/>", node(("calcPr", 1)), .setAttribute(fullCalculation, "1")),
        ]
        for (tail, site, operation) in cases {
            let plan = try await Book(tail: tail).plan([Self.recalculated])
            #expect(plan.asksToRecalculate)
            #expect(plan.parts.map(\.part) == [workbook, sheet])
            #expect(
                plan.parts.first?.edits == [PlannedContentEdit(site: site, operation: operation, fix: nil)], "\(tail)")
            // the formula stays, so the chain does too
            #expect(plan.removedParts.isEmpty)
        }
        let asked = try await Book(tail: "<calcPr fullCalcOnLoad=\"1\"/>").plan([Self.recalculated])
        #expect(asked.asksToRecalculate && asked.parts.map(\.part) == [sheet])
        await #expect(throws: ContentError.execution(.sourcePartUnreadable(workbook))) {
            try await Book(tail: "<calcPr/><calcPr/>").plan([Self.recalculated])
        }
    }

    @Test func aResultIsNotRemovedSilently() async throws {
        let value = edit(.cell(Self.b1, .value), .remove)
        await #expect(throws: problem(1, .lossNotShown)) { try await Book().plan([fix(1, [value])]) }
        // no formula is left to calculate
        let plan = try await Book().plan([fix(1, [value, edit(.cell(Self.b1, .formula), .remove)])])
        #expect(!plan.asksToRecalculate)
    }

    @Test func aRelationshipIsNotPutWhereNobodyReadsIt() async throws {
        let link = try #require(
            SmallElement(XMLName(.packageRelationships, "Relationship"), [.init(XMLName(nil, "Id"), "r5")]))
        let fixes = [fix(1, [edit(node(), .insert(link, before: 0), in: workbookRels)])]
        #expect(try await Book().plan(fixes).parts.map(\.part) == [workbookRels])
        for namespace in ["-1", "", "\(main)package/2006/Relationships"] {
            await #expect(throws: ContentError.execution(.blocked([.unreadableRelationships])), "\(namespace)") {
                try await Book(relationshipsNamespace: namespace).plan(fixes)
            }
        }
    }

    // MARK: the chain of calculation

    private func expectChainRemoved(_ plan: ContentPlan, _ comment: Comment) {
        #expect(plan.removedParts == [chain], comment)
        let own = plan.parts.flatMap { part in part.edits.filter { $0.fix == nil }.map { (part.part, $0) } }
        #expect(own.map(\.0) == [.contentTypes, workbookRels], comment)
        #expect(own.map(\.1.site) == [node(("Override", 3)), node(("Relationship", 1))], comment)
        #expect(own.allSatisfy { $0.1.operation == .remove }, comment)
    }

    @Test func aLostFormulaTakesTheChainAlong() async throws {
        let losing = [
            edit(.cell(Self.b1, .formula), .remove), edit(.cell(Self.b1, .content), .remove),
            edit(.cell(Self.b1, .content), .setInlineString("a")),
            edit(try cell(2, 2, .content), .remove),  // found without an address of its own
            edit(node(("sheetData", 0)), .remove), edit(node(("sheetData", 0), ("row", 1)), .remove),
            edit(node(("sheetData", 0), ("row", 0), ("c", 1)), .setText("")),
            edit(node(("sheetData", 0), ("row", 0), ("c", 1), ("f", 0)), .remove),
        ]
        for (index, edit) in losing.enumerated() {
            expectChainRemoved(try await Book().plan([fix(1, [edit])]), "\(index)")
        }
    }

    @Test func theChainStaysWhenNoFormulaIsLost() async throws {
        let keeping = [
            edit(.cell(Self.b1, .formula), .setFormula("A1")), edit(.cell(Self.b1, .formula), .setText("A1")),
            edit(.cell(Self.b1, .value), .setText("1")), edit(try cell(1, 1, .content), .remove),
            edit(try cell(2, 1, .content), .setInlineString("a")),
            edit(try cell(9, 9, .content), .setInlineString("a")),
            edit(node(("sheetData", 0), ("row", 0), ("c", 0)), .remove),
            edit(node(("sheetData", 0), ("row", 0), ("c", 1), ("v", 1)), .setText("1")),
        ]
        for (index, edit) in keeping.enumerated() {
            let plan = try await Book().plan([fix(1, [edit])])
            #expect(plan.removedParts.isEmpty && plan.parts.map(\.part) == [sheet], "\(index)")
        }
    }

    @Test func aChainThatIsNotCertainRefusesTheList() async throws {
        let losing = [fix(1, [edit(.cell(Self.b1, .formula), .remove)])]
        let books = [
            Book(chainText: "<other/>"), Book(chainDeclared: false), Book(chainRelated: false),
            Book(chainText: "<calcChain xmlns=\"\(main)spreadsheetml/2006/main\""),
        ]
        for (index, book) in books.enumerated() {
            await #expect(throws: ContentError.execution(.sourcePartUnreadable(chain)), "\(index)") {
                try await book.plan(losing)
            }
            // it is no hindrance to a list that keeps the formulas
            await #expect(throws: Never.self, "\(index)") {
                try await book.plan([fix(1, [edit(.cell(Self.b1, .value), .setText("1"))])])
            }
        }
        let none = try await Book(chainText: nil, chainDeclared: false, chainRelated: false).plan(losing)
        #expect(none.removedParts.isEmpty && none.parts.map(\.part) == [sheet])
    }

    @Test func theModuleMayTakeTheRelationshipOfALostChainItself() async throws {
        let book = Book(chainText: nil)
        let edits = [
            edit(.cell(Self.b1, .formula), .remove),
            edit(node(("Relationship", 1)), .remove, in: workbookRels),
        ]
        let plan = try await book.plan([fix(1, edits)])
        #expect(plan.removedParts.isEmpty)
        #expect(plan.parts.map(\.part) == [.contentTypes, workbookRels, sheet])
        #expect(plan.parts.map { $0.edits.map(\.fix) } == [[nil], [plan.fixes[0]], [plan.fixes[0]]])
        let other = edit(node(("Relationship", 1)), .setAttribute(XMLName(nil, "Target"), "a.xml"), in: workbookRels)
        await #expect(throws: problem(1, .sameSite)) { try await Book().plan([fix(1, [edits[0], other])]) }
        await #expect(throws: problem(1, .unfitOperation)) {
            try await Book().plan([fix(1, [edits[0], edit(node(), .setText(""), in: chain)])])
        }
    }

    // MARK: blockers

    @Test func aBrokenRelationshipIsLiftedOnlyByMendingIt() async throws {
        let theme = "<Relationship Id=\"r5\" Type=\"\(office)theme\" Target=\"theme/theme1.xml\"/>"
        let book = Book(relationships: theme)
        let link = node(("Relationship", 1))
        let target = XMLName(nil, "Target")
        let mending: [ContentOperation] = [.remove, .setAttribute(target, "worksheets/sheet1.xml")]
        for operation in mending {
            let plan = try await book.plan([fix(1, [edit(link, operation, in: workbookRels)])])
            #expect(plan.parts.map(\.part) == [workbookRels])
        }
        let leaving = [
            edit(link, .setAttribute(target, nil), in: workbookRels),
            edit(link, .setAttribute(XMLName(nil, "Id"), "r6"), in: workbookRels),
            edit(node(("Relationship", 0)), .remove, in: workbookRels),
            edit(try cell(1, 1, .value), .setText("1")),
        ]
        for (index, edit) in leaving.enumerated() {
            await #expect(throws: ContentError.execution(.blocked([.brokenRelationship])), "\(index)") {
                try await book.plan([fix(1, [edit])])
            }
        }
    }

    @Test func noOtherBlockerIsLifted() async throws {
        let fixes = [fix(1, [edit(try cell(1, 1, .value), .setText("1"))])]
        await #expect(throws: ContentError.execution(.sourceNotWritable)) {
            try await Book(strict: true).plan(fixes)
        }
        await #expect(throws: ContentError.execution(.blocked([.extensionMismatch]))) {
            try await Book(fileExtension: "xlsm").plan(fixes)
        }
    }
}
