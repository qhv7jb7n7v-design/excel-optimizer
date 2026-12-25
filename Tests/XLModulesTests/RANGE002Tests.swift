import Crypto
import Foundation
import Testing
import XLPackage

@testable import XLCore
@testable import XLModules

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
private let sheet1 = PartName(rawValue: "/xl/worksheets/sheet1.xml")

private struct Book {
    let url: URL
    let gate: PreflightResult
    let package: any ReadOnlyPackage
    let context: AnalysisContext

    init(_ url: URL) async throws {
        self.url = url
        gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
        package = try #require(gate.package)
        context = try #require(gate.context)
    }

    func lines(declined: Set<WriteConfirmation> = []) async throws -> OptimizerOutput {
        try await LineStyleOptimizer(declined: declined).propose(package, context: context)
    }

    /// The plan of the chosen operations, merged by the Planner as the write gets it.
    func plan(_ outputs: [OptimizerOutput]) throws -> ExecutionPlan {
        let opportunities = outputs.flatMap(\.opportunities)
        let planner = try Planner(policy: context.policy, opportunities: opportunities)
        return try planner.plan(selection: Set(opportunities.map(\.id)))
    }

    func bytes(_ source: some ByteSource) throws -> [UInt8] {
        var result: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        while true {
            let count = try buffer.withUnsafeMutableBytes { try source.read(into: $0) }
            if count == 0 { return result }
            result += buffer[..<count]
        }
    }

    /// The sheet as the write would make it.
    func edited(_ part: PartName, _ edit: SheetEdit) throws -> [UInt8] {
        let cut = try SheetCutter.locate(edit, in: package.stream(part), limits: context.limits)
        return try bytes(PatchedSource(package.stream(part), patches: cut.patches))
    }

    /// The whole write, L1 included, with every confirmation the plan asks for.
    func write(_ plan: ExecutionPlan, to target: URL) async throws -> ExecutionReport {
        let request = ExecutionRequest(
            plan: plan, granted: Set(plan.requiredConfirmations), destination: .sibling(target, overwrite: false),
            source: url, requireSaving: true)
        return try await Executor.execute(request, source: gate, progress: NoExecutionProgress())
    }

    /// What L2 says about that copy.
    func differences(_ part: PartName, _ edit: SheetEdit) async throws -> [L2Difference] {
        let copy = try edited(part, edit)
        let relationship = try #require(context.graph.relationships(from: nil).first { $0.kind == .officeDocument })
        guard case .part(let workbook) = relationship.target else { return [] }
        let stylesPart = try L2Styles.part(graph: context.graph, mainPart: workbook)
        let styles = try L2Styles.read(stylesPart.map { try package.stream($0) }, limits: context.limits)
        return try await DeclaredChanges.check(
            part, source: L2SheetSource(part, in: package),
            copy: L2SheetSource { () throws(PartReadError) -> any ByteSource in MemoryByteSource(copy) },
            sourceStyles: styles, copyStyles: styles,
            related: L2Areas.related(to: part, graph: context.graph, package: package, limits: context.limits),
            edit: edit, limits: context.limits)
    }
}

/// Rows, `col` elements, cells and `dimension` of a sheet as they stand in the XML.
private final class Lines: XMLEventHandler {
    private static let elements = ["row", "col", "c", "cols", "dimension"]
    private static let attributes = ["r", "ref", "s", "customFormat", "min", "max", "style"]
    private static let names = Names(
        elements.map { XMLName(.spreadsheetML, $0) } + attributes.map { XMLName(nil, $0) })

    var rows: [Int] = []
    var styledRows: Set<Int> = []
    var columns: [String] = []
    var styledColumns: Set<String> = []
    var hasColumnList = false
    var cells: [String] = []
    var dimension: String?

    init(_ bytes: [UInt8]) throws {
        _ = try readXML(
            MemoryByteSource(bytes), vocabulary: Self.names.vocabulary, limits: ReadLimits(), handler: self)
    }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        func value(_ name: String) -> String? { Self.names.attribute(XMLName(nil, name), of: element) }
        func isA(_ name: String) -> Bool {
            element.name != nil && element.name == Self.names[XMLName(.spreadsheetML, name)]
        }
        if isA("dimension") {
            dimension = value("ref")
        } else if isA("cols") {
            hasColumnList = true
        } else if isA("col") {
            let name = Self.letters(Int(value("min") ?? "") ?? 0) + ":" + Self.letters(Int(value("max") ?? "") ?? 0)
            columns.append(name)
            if value("style") != nil { styledColumns.insert(name) }
        } else if isA("row") {
            let number = value("r").flatMap { Int($0) } ?? (rows.last ?? 0) + 1
            rows.append(number)
            if value("s") != nil || value("customFormat") != nil { styledRows.insert(number) }
        } else if isA("c") {
            cells.append(value("r") ?? "?")
        }
        return .proceed
    }

    private static func letters(_ column: Int) -> String {
        var name = ""
        var rest = column
        while rest > 0 {
            name = String(UnicodeScalar(UInt8(ascii: "A") + UInt8((rest - 1) % 26))) + name
            rest = (rest - 1) / 26
        }
        return name
    }
}

private func edits(_ plan: ExecutionPlan) -> [PartName: SheetEdit] {
    var found: [PartName: SheetEdit] = [:]
    for change in plan.changes {
        if case .editSheet(let edit) = change.action { found[change.part] = edit }
    }
    return found
}

private func codes(_ output: OptimizerOutput) -> [String] { output.findings.map(\.code.rawValue).sorted() }

/// Rows and column elements kept for each reason, as the findings say it.
private func kept(_ output: OptimizerOutput) throws -> (rows: [String: Int], columns: [String: Int]) {
    var rows: [String: Int] = [:]
    var columns: [String: Int] = [:]
    for finding in output.findings where finding.code.rawValue.hasPrefix("RANGE-002.kept") {
        let arguments = finding.message.arguments
        guard arguments.count == 4, case .literal(let reason) = arguments[0], case .integer(let row) = arguments[1],
            case .integer(let column) = arguments[2]
        else {
            Issue.record("arguments of \(finding.code.rawValue)")
            continue
        }
        if row > 0 { rows[reason] = Int(row) }
        if column > 0 { columns[reason] = Int(column) }
    }
    return (rows, columns)
}

/// The reasons of `rowsKept` or `colsKept` of the reference, counted.
private func reasons(_ value: JSONValue?) -> [String: Int] {
    var found: [String: Int] = [:]
    for entry in value?.array ?? [] { found[entry.array?.last?.string ?? "?", default: 0] += 1 }
    return found
}

private func withFolder<Result>(_ body: (URL) async throws -> Result) async throws -> Result {
    let folder = FileManager.default.temporaryDirectory.appending(path: "range002-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    return try await body(folder)
}

private func crc32(_ bytes: [UInt8]) -> UInt32 {
    var value = UInt32.max
    for byte in bytes {
        value ^= UInt32(byte)
        for _ in 0..<8 { value = (value >> 1) ^ (value & 1 == 1 ? 0xEDB8_8320 : 0) }
    }
    return ~value
}

private func sha256(_ bytes: [UInt8]) -> String {
    SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
}

private func withBook<Result>(
    sheet: String, root: String = "", extension type: String = "xlsx", _ body: (Book) async throws -> Result
) async throws -> Result {
    let xml = "<worksheet xmlns=\"\(main)\"\(root)>\(sheet)</worksheet>"
    var parts = smallWorkbook(sheet: xml)
    if type == "xlsm" {
        let types = String(decoding: parts[0].data, as: UTF8.self)
            .replacing(
                "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml",
                with: "application/vnd.ms-excel.sheet.macroEnabled.main+xml")
        parts[0] = PackagePart(parts[0].name, types)
    }
    return try await withFile(zip(parts), extension: type) { try await body(Book($0)) }
}

private let data = "<row r=\"1\"><c r=\"A1\"><v>1</v></c></row>"
/// A row below the data with a style, and an empty cell in it.
private let styled = "<row r=\"3\" s=\"0\" customFormat=\"1\"><c r=\"A3\" t=\"n\"/></row>"

@Suite struct RANGE002FixtureTests {
    /// The plan, applied, does to rows and columns what the reference does, alone and with RANGE-001, and L2 accepts
    /// every copy.
    @Test(arguments: ["alone", "both"])
    func fixtures(mode: String) async throws {
        var compared = 0
        for (file, expected) in try expectations("RANGE-002") {
            let book = try await Book(Fixtures.url("RANGE-002/\(file)"))
            let output = try await book.lines()
            let isOffered = expected["offered"]?.bool ?? false
            #expect(output.opportunities.count == (isOffered ? 1 : 0), "\(file)")
            guard let reference = expected[mode] else { continue }

            let found = try kept(output)
            #expect(found.rows == reasons(reference["rowsKept"]), "\(file)")
            #expect(found.columns == reasons(reference["colsKept"]), "\(file)")
            guard isOffered else { continue }

            var outputs = [output]
            if mode == "both" {
                outputs.append(try await RangeTrimOptimizer().propose(book.package, context: book.context))
            }
            let plan = try book.plan(outputs)
            #expect(plan.requiredConfirmations.contains(.futureInputFormat))
            for (part, edit) in edits(plan) {
                let before = try Lines(book.bytes(book.package.stream(part)))
                let after = try Lines(book.edited(part, edit))
                let rows = Set((reference["rows"]?.array ?? []).compactMap(\.int))
                let gone = Set((reference["rowsRemoved"]?.array ?? []).compactMap(\.int))
                #expect(before.rows.filter { !gone.contains($0) } == after.rows, "\(file) \(mode)")
                #expect(after.styledRows == before.styledRows.subtracting(rows).subtracting(gone), "\(file) \(mode)")
                let lost = Set(reference["cols"]?.strings ?? [])
                let dropped = Set(reference["colsDropped"]?.strings ?? [])
                #expect(before.columns.filter { !dropped.contains($0) } == after.columns, "\(file) \(mode)")
                #expect(after.styledColumns == before.styledColumns.subtracting(lost), "\(file) \(mode)")
                #expect(after.hasColumnList == !after.columns.isEmpty, "\(file) \(mode)")
                let removed = Set(reference["removedCells"]?.strings ?? [])
                #expect(before.cells.filter { !removed.contains($0) } == after.cells, "\(file) \(mode)")
                let dimension = reference["newDimension"]?.string
                #expect(
                    after.dimension == (mode == "both" ? dimension ?? after.dimension : before.dimension), "\(file)")
                #expect(try await book.differences(part, edit) == [], "\(file) \(mode)")
                compared += 1
            }
        }
        #expect(compared >= 8, "\(compared)")
    }

    /// The two operations carry the very same basis, and their merged plan the counts of both.
    @Test func togetherWithRange001() async throws {
        let book = try await Book(Fixtures.url("RANGE-002/pos_row_style.xlsx"))
        let lines = try await book.lines()
        let cells = try await RangeTrimOptimizer().propose(book.package, context: book.context)
        let alone = try #require(edits(try book.plan([lines]))[sheet1])
        let both = try #require(edits(try book.plan([lines, cells]))[sheet1])
        #expect(alone.cells == nil && alone.lines != nil)
        #expect(both.cells != nil && both.lines == alone.lines && both.basis == alone.basis)
    }

    @Test func opportunity() async throws {
        let opportunity = try #require(
            try await Book(Fixtures.url("RANGE-002/pos_row_style.xlsx")).lines().opportunities.first)
        #expect(opportunity.id == OpportunityID(rawValue: "RANGE-002"))
        #expect(opportunity.risk == .medium && !opportunity.selectedByDefault)
        #expect(opportunity.benefit == .tidy)
        #expect(opportunity.confirmations == [.futureInputFormat])
    }

    /// With macros the used range is asked about as well, also without RANGE-001 (RANGE-002, 13).
    @Test func workbookWithMacros() async throws {
        let book = try await Book(Fixtures.url("RANGE-002/pos_macro_book.xlsm"))
        let lines = try await book.lines()
        #expect(lines.opportunities.first?.confirmations == [.futureInputFormat, .usedRangeChange])
        #expect(try book.plan([lines]).requiredConfirmations == [.futureInputFormat, .usedRangeChange])
        try await withBook(sheet: "<sheetData>\(data)\(styled)</sheetData>", extension: "xlsm") { book in
            let lines = try await book.lines()
            let cells = try await RangeTrimOptimizer().propose(book.package, context: book.context)
            #expect(try book.plan([lines, cells]).requiredConfirmations == [.futureInputFormat, .usedRangeChange])
            for refused in [WriteConfirmation.usedRangeChange, .futureInputFormat] {
                #expect(try await book.lines(declined: [refused]).opportunities.isEmpty, "\(refused)")
            }
        }
    }

    @Test func refusedConfirmation() async throws {
        for (file, expected) in try expectations("RANGE-002") where expected["offered"]?.bool == true {
            let output = try await Book(Fixtures.url("RANGE-002/\(file)")).lines(declined: [.futureInputFormat])
            #expect(output.opportunities.isEmpty && output.findings.isEmpty, "\(file)")
        }
    }

    @Test func blockedAndBinaryWorkbooks() async throws {
        for file in ["neg_cell_offset.xlsx", "neg_binary.xlsb"] {
            let output = try await Book(Fixtures.url("RANGE-002/\(file)")).lines()
            #expect(output.opportunities.isEmpty && output.findings.isEmpty, "\(file)")
        }
    }

    /// Validation nobody can read: no plan and no counts for the sheet.
    @Test func unreadableInput() async throws {
        let rows = "<sheetData>\(data)\(styled)</sheetData>"
        let rest = "<dataValidations><dataValidation sqref=\"?\"/></dataValidations>"
        try await withBook(sheet: rows + rest) { book in
            let output = try await book.lines()
            #expect(output.opportunities.isEmpty && output.findings.isEmpty)
        }
    }

    /// A sheet that is left as it is belongs to RANGE-001.
    @Test func skippedSheets() async throws {
        let sheet =
            "<sheetData>\(data)\(styled)</sheetData><cols><col min=\"5\" max=\"5\" style=\"1\"/></cols>"
        try await withBook(sheet: sheet, extension: "xlsm") { book in
            let output = try await book.lines()
            #expect(codes(output) == [])
        }
        try await withBook(
            sheet: "<sheetFormatPr zeroHeight=\"x\"/><sheetData>\(data)\(styled)</sheetData>", extension: "xlsm"
        ) { book in
            let alone = try await book.lines()
            #expect(alone.opportunities.isEmpty && alone.findings.isEmpty)
        }
    }

    /// A row without `r` that stays would move into the place of the one that goes.
    @Test func rowsWithoutANumber() async throws {
        let gone = "<row r=\"3\" s=\"0\" customFormat=\"1\"/>"
        for (rows, isOffered) in [
            ("\(gone)<row ht=\"5\"/>", false), ("\(gone)<row r=\"4\" ht=\"5\"/>", true), ("\(gone)<row/>", false),
            ("\(gone)<row s=\"0\" customFormat=\"1\"/>", true),
        ] {
            try await withBook(
                sheet: "<sheetFormatPr defaultRowHeight=\"15\"/><sheetData>\(data)\(rows)</sheetData>"
            ) { book in
                let output = try await book.lines()
                #expect(output.opportunities.count == (isOffered ? 1 : 0), "\(rows)")
                for (part, edit) in isOffered ? edits(try book.plan([output])) : [:] {
                    #expect(try await book.differences(part, edit) == [])
                }
            }
        }
    }

    /// Every attribute the cut takes for a usual one, and look-alikes of it in another namespace or written in an
    /// unusual way: what is offered, alone and together, passes L2.
    @Test func attributesAreTheOnesL2Knows() async throws {
        let ac = "http://schemas.microsoft.com/office/spreadsheetml/2009/9/ac"
        let root = " xmlns:x14ac=\"\(ac)\" xmlns:b=\"\(ac)\" xmlns:z=\"urn:z\" xmlns:m=\"\(main)\""
        let own = " x14ac:dyDescent=\"0.25\""
        let format = "<sheetFormatPr defaultColWidth=\"9\" defaultRowHeight=\"15\""
        let same = "<row r=\"3\"\(own)><c r=\"A3\"/></row>"
        let first = "<col min=\"5\" max=\"5\" style=\"0\"/>"
        /// With one more attribute; an attribute twice is no XML.
        func tag(_ start: String, _ text: String) -> String {
            start.contains("\(text.prefix { $0 != "=" })=") ? start : start + text
        }
        var sheets: [(root: String, sheet: String)] = []
        func lines(_ text: String) {
            let rows =
                "\(tag("<row r=\"3\"", text))><c r=\"A3\"/></row>"
                + "\(tag("<row r=\"4\" s=\"0\" customFormat=\"1\"", text))/>"
                + "<row r=\"5\">\(tag("<c r=\"A5\"", text))/></row>"
            let column = tag("<col min=\"6\" max=\"6\" style=\"0\"", text)
            sheets.append(
                (root, "\(format)\(own)/><cols>\(first)\(column)/></cols><sheetData>\(data)\(same)</sheetData>"))
            sheets.append((root, "\(format)\(own)/><cols>\(first)</cols><sheetData>\(data)\(rows)</sheetData>"))
        }
        func frame(_ text: String) {
            let columns = "<cols>\(first)<col min=\"6\" max=\"6\" style=\"0\" width=\"9\"/></cols>"
            for own in ["", own] {
                sheets.append((root, "\(tag(format + own, text))/>\(columns)<sheetData>\(data)\(same)</sheetData>"))
            }
            sheets.append((root, "\(format)\(own)/>\(tag("<sheetData", text))>\(data)\(same)</sheetData>"))
        }
        let values = ["0", "3", " 3 ", "&#51;", "00000000003", "0.25", "9", "true", "n", ""]
        for name in ["r", "s", "t", "spans", "customFormat", "min", "max", "style", "width", "cm", "ht", "dyDescent"] {
            for value in values { lines(" \(name)=\"\(value)\"") }
            for prefix in ["z", "m", "x14ac", "b"] {
                lines(" \(prefix):\(name)=\"\(name == "dyDescent" ? "0.25" : "0")\"")
            }
        }
        // the number of the row and the range of the column are there already
        for value in values {
            sheets.append((root, "<sheetData>\(data)<row r=\"\(value)\"><c/></row></sheetData>"))
            for column in [
                "min=\"\(value)\" max=\"9\" style=\"0\"", "min=\"3\" max=\"\(value)\" style=\"0\"",
                "min=\"3\" max=\"3\" style=\"\(value)\"",
            ] {
                sheets.append((root, "<cols><col \(column)/></cols><sheetData>\(data)</sheetData>"))
            }
            let row = "<row r=\"3\" s=\"\(value)\" customFormat=\"1\"/><row r=\"4\" s=\"0\" customFormat=\"\(value)\"/>"
            sheets.append((root, "<sheetData>\(data)\(row)\(same)</sheetData>"))
        }
        for name in ["z:dyDescent", "b:dyDescent", "dyDescent", "zeroHeight", "z:zeroHeight", "z:defaultColWidth"] {
            for value in ["0", "0.25", "&#48;"] { frame(" \(name)=\"\(value)\"") }
        }
        for text in [
            " xmlns:z=\"urn:y\"", " xmlns:x14ac=\"urn:y\"", " xmlns:x14ac=\"\(ac)\"", " xml:space=\"preserve\"",
        ] {
            lines(text)
            frame(text)
        }
        for uri in ["urn:y", "&#104;ttp" + ac.dropFirst(4), ac] {
            sheets.append((" xmlns:x14ac=\"\(uri)\"", "\(format)\(own)/><sheetData>\(data)\(same)</sheetData>"))
        }

        let checked = try await forEachPart(sheets, width: 4) { root, sheet in
            try await withBook(sheet: sheet, root: root) { book in
                let cells = try await RangeTrimOptimizer(declined: []).propose(book.package, context: book.context)
                let lines = try await book.lines()
                var offered = 0
                for outputs in [[cells], [lines], [cells, lines]] {
                    for (part, edit) in edits(try book.plan(outputs)) {
                        offered += 1
                        let found = try await book.differences(part, edit)
                        #expect(found == [], "\(root) \(sheet)")
                    }
                }
                return offered
            }
        }
        #expect(checked.reduce(0, +) > 500)
    }

    @Test func theSameEveryTime() async throws {
        for file in ["pos_row_style.xlsx", "neg_input_area.xlsx", "neg_row_visible.xlsx", "pos_column_style.xlsx"] {
            let url = Fixtures.url("RANGE-002/\(file)")
            let first = try await Book(url).lines()
            for _ in 0..<3 {
                let again = try await Book(url).lines()
                #expect(again.opportunities == first.opportunities && again.findings == first.findings, "\(file)")
            }
        }
    }
}

// MARK: - the whole write

/// SHA-256 of the sheet as the reference edits it (`plan` of range002_measure.py and `trimmed_sheet`), alone and
/// with RANGE-001. The fixtures have one sheet.
private let referenceSheets: [String: (alone: String, both: String)] = [
    "pos_alignment.xlsx": (
        "7ce4b6a1477d99218893b62c6ad525ae7de06413fecea6f46af3e655cb286022",
        "7ce4b6a1477d99218893b62c6ad525ae7de06413fecea6f46af3e655cb286022"
    ),
    "pos_all_columns_dropped.xlsx": (
        "be789adc4311e78cc1b1660fd7ef26678a1eb8e392515dfb8ca5612428903dcf",
        "be789adc4311e78cc1b1660fd7ef26678a1eb8e392515dfb8ca5612428903dcf"
    ),
    "pos_column_style.xlsx": (
        "bdb927aa25defd222cec1b4bf0f6c1d24f88a28f7a3b1c40985eda72e8f6bb9f",
        "bdb927aa25defd222cec1b4bf0f6c1d24f88a28f7a3b1c40985eda72e8f6bb9f"
    ),
    "pos_formula_ranges.xlsx": (
        "1081410df27625374c8703e0557218b3dd4411dd87dfe2a01a64bfb943f4e0f0",
        "1081410df27625374c8703e0557218b3dd4411dd87dfe2a01a64bfb943f4e0f0"
    ),
    "pos_pivot_filters.xlsx": (
        "219cc48acbea92521759819ca2d7d38092d1cc829da9ad4e49ffe3076c0d8daa",
        "219cc48acbea92521759819ca2d7d38092d1cc829da9ad4e49ffe3076c0d8daa"
    ),
    "pos_format_reference.xlsx": (
        "fe8a7d773dca713642972b151477f7805dc44cfcf7780846eb76db0f018d17f0",
        "fe8a7d773dca713642972b151477f7805dc44cfcf7780846eb76db0f018d17f0"
    ),
    "pos_row_height.xlsx": (
        "b5f4687f1e303a0519913fb45f8c48801f9d6d6ca1eeac0ffb7434e9efcf3261",
        "b5f4687f1e303a0519913fb45f8c48801f9d6d6ca1eeac0ffb7434e9efcf3261"
    ),
    "pos_no_sheet_format.xlsx": (
        "98d2ecc91d4d5b1c1106d606a014c10b9156d00fc3f5180f2cbdbbd474faa0bb",
        "f369f5d5fb8d6f0044fb6e733d5c90744ceb519a9bb1e70281a83c4dccbe01af"
    ),
    "pos_row_height_of_sheet.xlsx": (
        "d9fe1018a1b74d8c9b4e2ed5d53df24bdfb53c61dcc56292ea98bf4126e3c67d",
        "d9fe1018a1b74d8c9b4e2ed5d53df24bdfb53c61dcc56292ea98bf4126e3c67d"
    ),
    "pos_hidden_by_default.xlsx": (
        "4ff0a9e4782431b9a5eb70beedb36147e683a1d740ead5e976254e9a752314b8",
        "4ff0a9e4782431b9a5eb70beedb36147e683a1d740ead5e976254e9a752314b8"
    ),
    "pos_macro_book.xlsm": (
        "df1351419d3981098232b7c61b9405095814c47524330474bdd595c069155ce0",
        "df1351419d3981098232b7c61b9405095814c47524330474bdd595c069155ce0"
    ),
    "pos_markup_variants.xlsx": (
        "ce7388aa3a654b16f333ce7417eea741ab4ab023d673e393bf0dffac43e8f49d",
        "ce7388aa3a654b16f333ce7417eea741ab4ab023d673e393bf0dffac43e8f49d"
    ),
    "pos_row_same_as_columns.xlsx": (
        "e3fde6248762d1103ea61f650ad41e16b5346965cfec0c0a205c776196b8ebbc",
        "e3fde6248762d1103ea61f650ad41e16b5346965cfec0c0a205c776196b8ebbc"
    ),
    "pos_row_style.xlsx": (
        "6eb3479694ba19d4e1f717ef8038ed3c802a7fe1e2fc269763693b0eb6c8412c",
        "788622add85e50bdd4fddfa2e03a42cd90bd76798a5768faa6fcabf730262723"
    ),
    "pos_strict.xlsx": (
        "356addedebec5e6818049291c0951560d469e5fa6a68e3a984e1739a8832e8dd",
        "356addedebec5e6818049291c0951560d469e5fa6a68e3a984e1739a8832e8dd"
    ),
]

@Suite struct RANGE002WriteTests {
    @Test(arguments: ["alone", "both"])
    func theWrittenSheetIsTheOneOfTheReference(mode: String) async throws {
        let offered = try expectations("RANGE-002").filter { $0.1["offered"]?.bool == true }.map(\.0)
        #expect(offered.sorted() == referenceSheets.keys.sorted())
        for (file, reference) in referenceSheets.sorted(by: { $0.key < $1.key }) {
            let book = try await Book(Fixtures.url("RANGE-002/\(file)"))
            var outputs = [try await book.lines()]
            if mode == "both" {
                outputs.append(try await RangeTrimOptimizer().propose(book.package, context: book.context))
            }
            let plan = try book.plan(outputs)
            let source = sha256([UInt8](try Data(contentsOf: book.url)))
            try await withFolder { folder in
                let target = folder.appending(path: file)
                let report = try await book.write(plan, to: target)
                #expect(report.resultSize > 0, "\(file)")
                let copy = try await Book(target)
                let sheet = try copy.bytes(copy.package.stream(sheet1))
                #expect(sha256(sheet) == (mode == "both" ? reference.both : reference.alone), "\(file) \(mode)")
            }
            #expect(sha256([UInt8](try Data(contentsOf: book.url))) == source, "\(file)")
        }
    }

    /// RANGE-002 is tidiness: its copy is written even when it is no smaller (ADR-0012, item 4). The row below the
    /// data repeats the rows of the data, style and all, so the compressor gets it for almost nothing as it is.
    @Test func theCopyIsWrittenWithoutASaving() async throws {
        let attributes = "ht=\"20\" s=\"0\" customFormat=\"1\" customHeight=\"1\""
        let dataRows = (1...9).map { "<row r=\"\($0)\" \(attributes)><c r=\"A\($0)\"><v>\($0)</v></c></row>" }
        let sheet = "<sheetData>\(dataRows.joined())<row r=\"11\" \(attributes)/></sheetData>"
        // the sheet comes compressed by our own codec, so that only the edit changes the size
        let xml = Array("<worksheet xmlns=\"\(main)\">\(sheet)</worksheet>".utf8)
        var parts = smallWorkbook()
        let index = try #require(parts.firstIndex { $0.name == "xl/worksheets/sheet1.xml" })
        parts[index] = PackagePart(parts[index].name, bytes: xml.withUnsafeBytes { Deflater.compress($0) })
        parts[index].method = 8
        parts[index].declaredSize = xml.count
        parts[index].crc = crc32(xml)
        try await withFile(zip(parts), extension: "xlsx") { url in
            try await withFolder { folder in
                let book = try await Book(url)
                let report = try await book.write(
                    try book.plan([try await book.lines()]), to: folder.appending(path: "copy.xlsx"))
                #expect(report.saved <= 0, "\(report.saved)")
                let copy = try await Book(report.target)
                let rows = try Lines(copy.bytes(copy.package.stream(sheet1)))
                #expect(rows.styledRows == Set(1...9) && rows.rows == Array(1...9) + [11])
            }
        }
    }
}

// MARK: - corpus

/// Numbers only, to be set against `Tools/range002_measure.py`: no name and nothing of a workbook but its path,
/// which stays in the output file. `XLOPT_LINES_LIST`: paths, one a line; `XLOPT_LINES_OUT`: JSON lines.
@Suite struct RANGE002CorpusTests {
    private static let list = ProcessInfo.processInfo.environment["XLOPT_LINES_LIST"]

    @Test(.enabled(if: list != nil)) func corpus() async throws {
        let paths = try String(contentsOfFile: Self.list ?? "", encoding: .utf8).split(separator: "\n")
        var out: [String] = []
        for path in paths {
            let gate = await preflight(URL(filePath: String(path)), limits: ReadLimits(), log: SilentLog())
            guard let context = gate.context, let package = gate.package, context.format.kind != .xlsb,
                context.policy.writeScope == .full, context.policy.writeBlockers.isEmpty
            else { continue }
            let output = try await LineStyleOptimizer().propose(package, context: context)
            let tallies = try await RangeTallies.load(from: package, context: context)
            let sheets: [[String: Any]] = tallies.sheets.filter { $0.input != nil }.map { sheet in
                let counts = sheet.tally.lineCounts
                func keptReasons(_ kept: SheetTally.Kept) -> [String: Int64] {
                    var found = Dictionary(
                        uniqueKeysWithValues: RangeTrimOptimizer.reasons(of: kept, tallies.visible).map {
                            ($0.key.rawValue, $0.value)
                        })
                    if kept.input > 0 { found[LineStyleOptimizer.validation] = kept.input }
                    if kept.crossesData > 0 { found[LineStyleOptimizer.crossesData] = kept.crossesData }
                    return found
                }
                return [
                    "part": sheet.part.rawValue, "rows": counts.rows, "cols": counts.columns,
                    "colsDropped": counts.removedColumns, "rowsAlone": counts.removedRowsAlone,
                    "rowsBoth": counts.removedRowsWithCells, "rowsKept": keptReasons(sheet.tally.keptRows),
                    "colsKept": keptReasons(sheet.tally.keptColumns),
                ]
            }
            let record: [String: Any] = [
                "path": String(path), "offered": output.opportunities.count, "blocked": tallies.isBlocked,
                "skipped": tallies.skipped.map(\.part.rawValue), "sheets": sheets,
            ]
            out.append(String(decoding: try JSONSerialization.data(withJSONObject: record), as: UTF8.self))
        }
        let target = ProcessInfo.processInfo.environment["XLOPT_LINES_OUT"] ?? ""
        try out.joined(separator: "\n").write(toFile: target, atomically: true, encoding: .utf8)
    }
}
