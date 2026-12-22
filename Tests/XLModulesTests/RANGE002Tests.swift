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
    let package: any ReadOnlyPackage
    let context: AnalysisContext

    init(_ url: URL) async throws {
        let gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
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

private func withBook<Result>(
    sheet: String, extension type: String = "xlsx", _ body: (Book) async throws -> Result
) async throws -> Result {
    let xml = "<worksheet xmlns=\"\(main)\">\(sheet)</worksheet>"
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

    /// With macros the used range is asked about only when cells go too (RANGE-002, 10).
    @Test func workbookWithMacros() async throws {
        let book = try await Book(Fixtures.url("RANGE-002/pos_macro_book.xlsm"))
        let lines = try await book.lines()
        #expect(lines.opportunities.first?.confirmations == [.futureInputFormat])
        #expect(try book.plan([lines]).requiredConfirmations == [.futureInputFormat])
        try await withBook(sheet: "<sheetData>\(data)\(styled)</sheetData>", extension: "xlsm") { book in
            let lines = try await book.lines()
            let cells = try await RangeTrimOptimizer().propose(book.package, context: book.context)
            #expect(try book.plan([lines, cells]).requiredConfirmations == [.futureInputFormat, .usedRangeChange])
            // RANGE-002 does not depend on the answer about the used range
            #expect(try await book.lines(declined: [.usedRangeChange]).opportunities.count == 1)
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

    /// A sheet that is left as it is belongs to RANGE-001, unless that one was refused as a whole.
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
            let refused = try await book.lines(declined: [.usedRangeChange])
            #expect(alone.findings.isEmpty)
            #expect(codes(refused) == ["RANGE-001.unreadableSheet"])
        }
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
