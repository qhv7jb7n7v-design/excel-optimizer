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
    let package: any ReadOnlyPackage
    let context: AnalysisContext

    init(_ url: URL) async throws {
        let gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
        package = try #require(gate.package)
        context = try #require(gate.context)
    }

    func propose(declined: Set<WriteConfirmation> = []) async throws -> OptimizerOutput {
        try await RangeTrimOptimizer(declined: declined).propose(package, context: context)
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
        try await differences(part, edit, copy: edited(part, edit))
    }

    func differences(_ part: PartName, _ edit: SheetEdit, copy: [UInt8]) async throws -> [L2Difference] {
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

/// Addresses of all cells and rows, and the text of `dimension`.
private final class CellList: XMLEventHandler {
    private static let names = Names(
        ["c", "row", "dimension"].map { XMLName(.spreadsheetML, $0) } + ["r", "ref"].map { XMLName(nil, $0) })
    private static let address = XMLName(nil, "r")

    var cells: [String] = []
    var rows: [Int] = []
    var dimension: String?
    private var column = 0

    init(_ bytes: [UInt8]) throws {
        _ = try readXML(
            MemoryByteSource(bytes), vocabulary: Self.names.vocabulary, limits: ReadLimits(), handler: self)
    }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        let address = Self.names.attribute(Self.address, of: element)
        if element.name == Self.names[XMLName(.spreadsheetML, "dimension")] {
            dimension = Self.names.attribute(XMLName(nil, "ref"), of: element)
        } else if element.name == Self.names[XMLName(.spreadsheetML, "row")] {
            rows.append(address.flatMap { Int($0) } ?? (rows.last ?? 0) + 1)
            column = 0
        } else if element.name == Self.names[XMLName(.spreadsheetML, "c")] {
            column = address.flatMap(KeepAreas.area)?.firstColumn ?? column + 1
            let row = rows.last ?? 0
            cells.append(CellArea(firstRow: row, firstColumn: column, lastRow: row, lastColumn: column).reference)
        }
        return .proceed
    }
}

/// Of the first operation: RANGE-001 where it is offered.
private func edits(_ output: OptimizerOutput) -> [PartName: SheetEdit] {
    var found: [PartName: SheetEdit] = [:]
    for change in output.opportunities.first?.changeSet.changes ?? [] {
        if case .editSheet(let edit) = change.action { found[change.part] = edit }
    }
    return found
}

private func codes(_ output: OptimizerOutput) -> [String] { output.findings.map(\.code.rawValue).sorted() }

private func arguments(_ output: OptimizerOutput, _ code: String) -> [[TextArgument]] {
    output.findings.filter { $0.code.rawValue == code }.map(\.message.arguments)
}

private func withBook<Result>(
    sheet: String, extension type: String = "xlsx", _ body: (Book) async throws -> Result
) async throws -> Result {
    let xml = "<worksheet xmlns=\"\(main)\">\(sheet)</worksheet>"
    return try await withFile(zip(smallWorkbook(sheet: xml)), extension: type) { try await body(Book($0)) }
}

private let data = "<row r=\"1\"><c r=\"A1\"><v>1</v></c></row>"
private let tail = "<row r=\"2\"><c r=\"A2\" t=\"n\"/></row>"

// MARK: - fixtures

@Suite struct RANGE001FixtureTests {
    /// The plan, applied, removes the cells and rows the reference names, and L2 accepts every copy.
    @Test func fixtures() async throws {
        var compared = 0
        var offered = 0
        for (file, expected) in try expectations("RANGE-001") {
            let book = try await Book(Fixtures.url("RANGE-001/\(file)"))
            let output = try await book.propose()
            let isOffered = expected["offered"]?.bool ?? false
            #expect(output.opportunities.contains { $0.id.rawValue == "RANGE-001" } == isOffered, "\(file)")
            guard isOffered else { continue }
            offered += 1
            let edits = edits(output)
            for (name, sheet) in expected["sheets"]?.object ?? [:] {
                let part = PartName(rawValue: "/\(name)")
                let removed = sheet["removedCells"]?.strings ?? []
                #expect((edits[part] != nil) == !removed.isEmpty, "\(file) \(name)")
                guard let edit = edits[part] else { continue }
                let before = try CellList(book.bytes(book.package.stream(part)))
                let after = try CellList(book.edited(part, edit))
                #expect(Set(before.cells).subtracting(after.cells) == Set(removed), "\(file) \(name)")
                #expect(before.cells.filter { !removed.contains($0) } == after.cells, "\(file) \(name)")
                let rows = sheet["removedRows"]?.array?.compactMap(\.int) ?? []
                #expect(before.rows.filter { !rows.contains($0) } == after.rows, "\(file) \(name)")
                #expect(before.dimension == nil || after.dimension == sheet["newDimension"]?.string, "\(file) \(name)")
                #expect(before.dimension != nil || after.dimension == nil, "\(file) \(name)")
                #expect(edit.cells?.expected == CellTrimCounts(cells: Int64(removed.count), rows: Int64(rows.count)))
                #expect(try await book.differences(part, edit) == [], "\(file) \(name)")
                compared += 1
            }
        }
        #expect(offered >= 18 && compared >= 20)
    }

    /// The reasons of the cells that stay, summed over the workbook.
    @Test func keptCells() async throws {
        var seen: Set<String> = []
        for (file, expected) in try expectations("RANGE-001") where expected["blockers"]?.strings == [] {
            // nothing but `otherMarkup` past the data: there is nothing to remove, so the sheet is not read again
            if file == "neg_other_markup.xlsx" { continue }
            let output = try await Book(Fixtures.url("RANGE-001/\(file)")).propose()
            var counts: [String: Int] = [:]
            for sheet in (expected["sheets"]?.object ?? [:]).values {
                for cell in sheet["keptCells"]?.array ?? [] { counts[cell.array?.last?.string ?? "?", default: 0] += 1 }
            }
            var found: [String: Int] = [:]
            for list in arguments(output, "RANGE-001.keptVisible") + arguments(output, "RANGE-001.keptProtected") {
                guard list.count == 3, case .literal(let reason) = list[0], case .integer(let count) = list[1] else {
                    Issue.record("\(file): arguments")
                    continue
                }
                found[reason] = Int(count)
            }
            #expect(found == counts, "\(file)")
            seen.formUnion(counts.keys)
        }
        #expect(
            seen.isSuperset(of: ["fill", "border", "alignment", "protection", "merge", "table", "formatReference"]))
    }

    /// A blocked workbook has the finding of A-05 and nothing of this module.
    @Test func blockedWorkbooks() async throws {
        var blocked = 0
        for (file, expected) in try expectations("RANGE-001") {
            guard let blockers = expected["blockers"]?.strings, !blockers.isEmpty else { continue }
            let book = try await Book(Fixtures.url("RANGE-001/\(file)"))
            let output = try await book.propose()
            if blockers == ["unreadableStyles"] {
                // only the check of the copy cannot read them, so the optimizer says it and not A-05
                #expect(output.opportunities.isEmpty && codes(output) == ["A-05.partUnreadable"], "\(file)")
                blocked += 1
                continue
            }
            #expect(output.opportunities.isEmpty && output.findings.isEmpty, "\(file)")
            let analysis = try await RangeAnalyzer().analyze(book.package, context: book.context)
            for blocker in blockers {
                #expect(analysis.findings.contains { $0.code.rawValue == "RANGE-001.\(blocker)" }, "\(file)")
            }
            blocked += 1
        }
        #expect(blocked == 14)
    }

    @Test(arguments: ["pos_macro_book.xlsm", "pos_macro_book_as_xlsx.xlsx"])
    func workbookWithMacros(file: String) async throws {
        let book = try await Book(Fixtures.url("RANGE-001/\(file)"))
        let opportunity = try #require(try await book.propose().opportunities.first)
        #expect(opportunity.risk == .medium && !opportunity.selectedByDefault)
        #expect(opportunity.confirmations == [.usedRangeChange])
        #expect(try await book.propose(declined: [.usedRangeChange]).opportunities.isEmpty)
        #expect(try await book.propose(declined: [.futureInputFormat]).opportunities.count == 1)
    }

    @Test func workbookWithoutMacros() async throws {
        let book = try await Book(Fixtures.url("RANGE-001/pos_tail_rows.xlsx"))
        let opportunity = try #require(try await book.propose(declined: [.usedRangeChange]).opportunities.first)
        #expect(opportunity.id.rawValue == "RANGE-001" && opportunity.module.rawValue == "RANGE-001")
        #expect(opportunity.risk == .low && opportunity.selectedByDefault && opportunity.benefit == .size)
        #expect(opportunity.confirmations.isEmpty)
        #expect(opportunity.changeSet.scope == .full)
        #expect(try #require(opportunity.heuristic).bytes > 0)
    }

    /// The same bytes of the plan, whatever the order in which the sheets are read.
    @Test(arguments: ["pos_cell_reference_forms.xlsx", "pos_protected_regions.xlsx", "pos_visible_kept.xlsx"])
    func deterministic(file: String) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var plans: Set<Data> = []
        var findings: Set<[Finding]> = []
        for _ in 0..<8 {
            let output = try await Book(Fixtures.url("RANGE-001/\(file)")).propose()
            plans.insert(try encoder.encode(output.opportunities))
            findings.insert(output.findings)
        }
        #expect(plans.count == 1 && findings.count == 1)
    }
}

// MARK: - written copies

/// The sheets of the fixtures after RANGE-001 as `Tools/range001_measure.py` makes them.
private enum Reference {
    /// Reads only: one line for each sheet of an offered workbook, "file<TAB>part<TAB>SHA-256".
    private static let script = """
        import hashlib, os, sys
        sys.path.insert(0, sys.argv[1])
        import range001_measure as R
        for path in sys.argv[2:]:
            plan = R.plan(path)
            if not plan.get("offered"): continue
            pkg = R.P.Package(path)
            for name, sheet in plan["sheets"].items():
                decision = dict(sheet, cuts=sheet["_cuts"])
                data = R.trimmed_sheet(pkg, name, decision, sheet["_scan"])
                print(os.path.basename(path), name, hashlib.sha256(data).hexdigest(), sep="\\t")
        """

    /// By file and part; nil when Python cannot run here.
    static let sheets: [String: [String: String]]? = {
        let tools = Fixtures.root.deletingLastPathComponent().deletingLastPathComponent().appending(path: "Tools")
        guard let files = try? Fixtures.files("RANGE-001") else { return nil }
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = ["python3", "-I", "-B", "-c", script, tools.path] + files.map(\.path)
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil, let data = try? output.fileHandleForReading.readToEnd() else { return nil }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        var found: [String: [String: String]] = [:]
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            let fields = line.split(separator: "\t").map(String.init)
            guard fields.count == 3 else { return nil }
            found[fields[0], default: [:]][fields[1]] = fields[2]
        }
        return found
    }()

    static func digest(_ bytes: [UInt8]) -> String {
        SHA256.hash(data: bytes).map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
    }
}

private func withFolder<Result>(_ body: (URL) async throws -> Result) async throws -> Result {
    let folder = FileManager.default.temporaryDirectory.appending(path: "range001-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    return try await body(folder)
}

/// Only RANGE-001, from the file to the copy, with L1.
private func write(
    _ source: URL, to target: URL, granted: Set<WriteConfirmation> = []
) async throws -> ExecutionReport {
    let gate = await preflight(source, limits: ReadLimits(), log: SilentLog())
    let context = try #require(gate.context)
    let package = try #require(gate.package)
    let output = try await RangeTrimOptimizer().propose(package, context: context)
    let plan = try Planner(policy: gate.policy, opportunities: output.opportunities).plan(
        selection: [OpportunityID(rawValue: "RANGE-001")])
    let request = ExecutionRequest(
        plan: plan, granted: granted, destination: .sibling(target, overwrite: false), source: source)
    return try await Executor.execute(request, source: gate, progress: NoExecutionProgress())
}

@Suite struct RANGE001WriteTests {
    /// Every offered fixture: the written sheets are the reference's to the byte, the other parts are the source's,
    /// L2 accepts the copy, the source is untouched, and the copy has nothing left to offer.
    @Test func fixtures() async throws {
        let reference = try #require(Reference.sheets, "python3 cannot run the reference")
        var written = 0
        var compared = 0
        for (file, expected) in try expectations("RANGE-001") where expected["offered"]?.bool == true {
            let url = Fixtures.url("RANGE-001/\(file)")
            let original = try Data(contentsOf: url)
            let source = try await Book(url)
            let edits = edits(try await source.propose())
            try await withFolder { folder in
                let target = folder.appending(path: file)
                // the confirmation of a workbook that can hold macros
                let report = try await write(url, to: target, granted: [.usedRangeChange])
                #expect(report.l1.passed, "\(file)")
                #expect(report.selected.map(\.rawValue) == ["RANGE-001"], "\(file)")
                #expect(try Data(contentsOf: url) == original, "\(file)")
                written += 1

                let copy = try await Book(target)
                let names = source.context.index.entries.map(\.entryName)
                #expect(copy.context.index.entries.map(\.entryName) == names, "\(file)")
                for part in source.context.index.parts {
                    let before = try source.bytes(source.package.stream(part))
                    let after = try copy.bytes(copy.package.stream(part))
                    guard let edit = edits[part] else {
                        #expect(after == before, "\(file) \(part.rawValue)")
                        continue
                    }
                    #expect(after != before, "\(file) \(part.rawValue)")
                    #expect(try await source.differences(part, edit, copy: after) == [], "\(file) \(part.rawValue)")
                    #expect(
                        Reference.digest(after) == reference[file]?[String(part.rawValue.dropFirst())],
                        "\(file) \(part.rawValue)")
                    compared += 1
                }
                let again = try await copy.propose()
                #expect(!again.opportunities.contains { $0.id.rawValue == "RANGE-001" }, "\(file)")
                #expect(codes(again).allSatisfy { $0.hasPrefix("RANGE-001.kept") }, "\(file)")
            }
        }
        #expect(written >= 18 && compared >= 20)
    }

    @Test func macrosNeedTheConfirmation() async throws {
        let url = Fixtures.url("RANGE-001/pos_macro_book.xlsm")
        try await withFolder { folder in
            let target = folder.appending(path: "copy.xlsm")
            for granted: Set<WriteConfirmation> in [[], [.futureInputFormat, .printerSettingsReset]] {
                await #expect(throws: ExecutionError.confirmationMissing([.usedRangeChange])) {
                    _ = try await write(url, to: target, granted: granted)
                }
                #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
            }
            let report = try await write(url, to: target, granted: [.usedRangeChange])
            #expect(report.l1.passed)
            #expect(FileManager.default.fileExists(atPath: target.path))
        }
        // refused before the plan: nothing to select
        #expect(try await Book(url).propose(declined: [.usedRangeChange]).opportunities.isEmpty)
    }

    /// Without macros nobody is asked.
    @Test func noConfirmationWithoutMacros() async throws {
        try await withFolder { folder in
            let report = try await write(
                Fixtures.url("RANGE-001/pos_tail_rows.xlsx"), to: folder.appending(path: "copy.xlsx"))
            #expect(report.l1.passed)
        }
    }

    @Test func theSameBytesTwice() async throws {
        try await withFolder { folder in
            let url = Fixtures.url("RANGE-001/pos_cell_reference_forms.xlsx")
            let copies = [folder.appending(path: "1.xlsx"), folder.appending(path: "2.xlsx")]
            for copy in copies { _ = try await write(url, to: copy) }
            #expect(try Data(contentsOf: copies[0]) == Data(contentsOf: copies[1]))
        }
    }
}

// MARK: - sheets that are left alone

@Suite struct RANGE001RefusalTests {
    @Test func aPlainTail() async throws {
        try await withBook(sheet: "<dimension ref=\"A1:A2\"/><sheetData>\(data)\(tail)</sheetData>") { book in
            let output = try await book.propose()
            #expect(output.findings.isEmpty)
            let edit = try #require(edits(output)[sheet1])
            #expect(edit.basis?.boundary == DataBoundary(maxRow: 1, maxColumn: 1))
            #expect(edit.lines == nil && edit.formats.isEmpty && edit.elements.isEmpty)
            #expect(try await book.differences(sheet1, edit) == [])
        }
    }

    /// What `SheetCutter` or L2 refuses is not offered, and said. L2 is asked directly about the ones it refuses.
    @Test(arguments: [
        "<sheetFormatPr defaultRowHeight=\"15\" zeroHeight=\"yes\"/><sheetData>%</sheetData>",
        "<dimension/><sheetData>%</sheetData>",
        "<dimension ref=\"A1\"/><dimension ref=\"A1\"/><sheetData>%</sheetData>",
        "<cols><col min=\"1\" max=\"1\"/></cols><cols><col min=\"2\" max=\"2\"/></cols><sheetData>%</sheetData>",
        "<cols><col min=\"2\" max=\"2\"/><col min=\"1\" max=\"1\"/></cols><sheetData>%</sheetData>",
        "<cols><col min=\"1\" max=\"1\"/></cols><sheetFormatPr defaultRowHeight=\"15\"/><sheetData>%</sheetData>",
        "<sheetData>%</sheetData><cols><col min=\"1\" max=\"1\"/></cols>",
        // without `r` they would move
        "<sheetData>%<row r=\"3\"><c r=\"A3\"/><c ph=\"1\"/></row></sheetData>",
        "<sheetFormatPr defaultRowHeight=\"15\"/><sheetData>%<row ht=\"5\"/></sheetData>",
    ])
    func refusedSheets(sheet: String) async throws {
        try await withBook(sheet: sheet.replacingOccurrences(of: "%", with: data + tail)) { book in
            let output = try await book.propose()
            #expect(output.opportunities.isEmpty)
            #expect(codes(output) == ["RANGE-001.unreadableSheet"])
            #expect(
                arguments(output, "RANGE-001.unreadableSheet")
                    == [[.sensitive(SensitiveText(value: "S", sensitivity: .userName))]])
            // the check is not stricter than it has to be: one of the two really refuses
            let tallies = try await RangeTallies.load(from: book.package, context: book.context)
            #expect(tallies.sheets.isEmpty && tallies.skipped.map(\.reason) == [.unexpectedMarkup])
            let basis = SheetBasis(boundary: DataBoundary(maxRow: 1, maxColumn: 1), styleClasses: [0], keep: [])
            let source = try book.package.stream(sheet1)
            guard let tally = try? SheetCutter.count(basis: basis, input: nil, in: source, limits: ReadLimits()) else {
                return
            }
            let edit = SheetEdit(basis: basis, cells: CellTrim(expected: tally.cellCounts))
            #expect(try await book.differences(sheet1, edit) != [])
        }
    }

    /// A blank form: RANGE-001 leaves it alone, A-05 names it, and a plan that says of a sheet the opposite of what it
    /// is, is refused by the cut and by L2, each on its own.
    @Test func aSheetWithoutData() async throws {
        let rows =
            "<row r=\"1\" s=\"0\" customFormat=\"1\"><c r=\"A1\"/><c r=\"B1\"/></row><row r=\"2\"><c r=\"A2\"/></row>"
        try await withBook(sheet: "<sheetData>\(rows)</sheetData>") { book in
            let output = try await book.propose()
            #expect(output.opportunities.map(\.id) == [RangeTrimOptimizer.noDataID] && output.findings.isEmpty)
            let analysis = try await RangeAnalyzer().analyze(book.package, context: book.context)
            #expect(analysis.findings.map(\.code.rawValue) == ["RANGE-001.tailNoData"])

            let edit = try #require(edits(output)[sheet1])
            let cells = try #require(edit.cells)
            #expect(cells.clearsSheetWithoutData && cells.expected.cells == 3)
            let copy = try book.edited(sheet1, edit)
            #expect(try await book.differences(sheet1, edit, copy: copy) == [])
            let forged = SheetEdit(basis: edit.basis, cells: CellTrim(expected: cells.expected))
            #expect(throws: SheetCutError.invalidEdit) { try book.edited(sheet1, forged) }
            #expect(try await book.differences(sheet1, forged, copy: copy) != [])
        }
        try await withBook(sheet: "<sheetData>\(data)\(tail)</sheetData>") { book in
            let output = try await book.propose()
            let edit = try #require(edits(output)[sheet1])
            let cells = try #require(edit.cells)
            #expect(!cells.clearsSheetWithoutData)
            let copy = try book.edited(sheet1, edit)
            let forged = SheetEdit(
                basis: edit.basis, cells: CellTrim(expected: cells.expected, clearsSheetWithoutData: true))
            #expect(throws: SheetCutError.invalidEdit) { try book.edited(sheet1, forged) }
            #expect(try await book.differences(sheet1, forged, copy: copy) != [])
        }
    }

    /// `RANGE-001.noData`: what the reference clears once it is confirmed, on every fixture that has it.
    @Test func sheetsWithoutDataOfTheFixtures() async throws {
        var compared = 0
        for (file, expected) in try expectations("RANGE-001") {
            let sheets = expected["noData"]?.object ?? [:]
            let book = try await Book(Fixtures.url("RANGE-001/\(file)"))
            let output = try await book.propose()
            let found = output.opportunities.first { $0.id == RangeTrimOptimizer.noDataID }
            #expect((found == nil) == sheets.isEmpty, "\(file)")
            guard let found else { continue }
            #expect(found.module == RangeTrimOptimizer.moduleID && found.risk == .medium && !found.selectedByDefault)
            let isMacro = file.hasSuffix("xlsm")
            #expect(found.confirmations == [.blankSheetFormats] + (isMacro ? [.usedRangeChange] : []), "\(file)")
            #expect(Set(found.changeSet.changes.map(\.part.rawValue)) == Set(sheets.keys.map { "/\($0)" }), "\(file)")
            for change in found.changeSet.changes {
                guard case .editSheet(let edit) = change.action else { continue }
                let sheet = sheets[String(change.part.rawValue.dropFirst())]
                let before = try CellList(book.bytes(book.package.stream(change.part)))
                let after = try CellList(book.edited(change.part, edit))
                let removed = sheet?["removedCells"]?.strings ?? []
                #expect(before.cells.filter { !removed.contains($0) } == after.cells, "\(file)")
                let rows = sheet?["removedRows"]?.array?.compactMap(\.int) ?? []
                #expect(before.rows.filter { !rows.contains($0) } == after.rows, "\(file)")
                #expect(after.dimension == sheet?["newDimension"]?.string, "\(file)")
                #expect(edit.cells?.expected == CellTrimCounts(cells: Int64(removed.count), rows: Int64(rows.count)))
                #expect(try await book.differences(change.part, edit) == [], "\(file)")
                compared += 1
            }
            let refused = try await book.propose(declined: [.blankSheetFormats])
            #expect(!refused.opportunities.contains { $0.id == RangeTrimOptimizer.noDataID }, "\(file)")
            #expect(refused.opportunities.count == output.opportunities.count - 1, "\(file)")
        }
        #expect(compared == 6)
    }

    /// A-05 has said it: overlapping columns, rows out of order, addresses off the sheet, a merge nobody can read,
    /// styles that are no numbers, inside the data too.
    @Test(arguments: [
        "<sheetData>%<row r=\"3\"><c r=\"A3\" s=\"x\"/></row></sheetData>",
        "<sheetData>%<row r=\"3\" s=\"1\" customFormat=\"maybe\"><c r=\"A3\"/></row></sheetData>",
        "<sheetData><row r=\"1\"><c r=\"A1\" s=\"x\"><v>1</v></c></row><row r=\"2\"><c r=\"A2\"/></row></sheetData>",
        "<sheetData><row r=\"1\" s=\"x\"><c r=\"A1\"><v>1</v></c></row><row r=\"2\"><c r=\"A2\"/></row></sheetData>",
        "<cols><col min=\"1\" max=\"3\"/><col min=\"2\" max=\"4\"/></cols><sheetData>%</sheetData>",
        "<sheetData>%<row r=\"3\"><x><c r=\"A3\"/></x></row></sheetData>",
        "<sheetData>%<row r=\"3\"><c r=\"A3\"><x><v>1</v></x></c></row></sheetData>",
        "<sheetData>%<row r=\"2\"/></sheetData>", "<sheetData>%<row r=\"3\"><c r=\"XFE3\"/></row></sheetData>",
        "<sheetData>%</sheetData><mergeCells><mergeCell ref=\"#REF!\"/></mergeCells>",
    ])
    func sheetsOfA05(sheet: String) async throws {
        try await withBook(sheet: sheet.replacingOccurrences(of: "%", with: data + tail)) { book in
            let output = try await book.propose()
            #expect(output.opportunities.isEmpty && output.findings.isEmpty)
            let analysis = try await RangeAnalyzer().analyze(book.package, context: book.context)
            #expect(analysis.findings.map(\.code.rawValue) == ["RANGE-001.unreadableSheet"])
        }
    }

    /// Found by the mutations: L2 refused the whole write, now the sheet is not offered, and said. The fixture as it
    /// is, is offered.
    @Test func mutationsOfARealTail() async throws {
        let url = try #require(
            Fixtures.files("RANGE-001").first { $0.lastPathComponent == "excel_tail_after_delete.xlsx" })
        let book = try await Book(url)
        // the small workbook has one style only
        let xml = try String(decoding: book.bytes(book.package.stream(sheet1)), as: UTF8.self)
            .replacing(" s=\"1\"", with: "")
        func found(_ old: String, _ new: String) async throws -> (offered: Int, findings: [String], analysis: [String])
        {
            #expect(xml.contains(old))
            return try await withFile(
                zip(smallWorkbook(sheet: xml.replacing(old, with: new))), extension: "xlsx"
            ) { file in
                let book = try await Book(file)
                let output = try await book.propose()
                let analysis = try await RangeAnalyzer().analyze(book.package, context: book.context)
                return (output.opportunities.count, codes(output), analysis.findings.map(\.code.rawValue))
            }
        }
        let refused = "RANGE-001.unreadableSheet"
        let plain = try await found("<c r=\"C64\"", "<c r=\"C64\"")
        #expect(plain.offered == 1 && plain.findings.isEmpty && !plain.analysis.contains(refused))
        let moved = try await found("<c r=\"C64\"", "<c v=\"C64\"")
        #expect(moved.offered == 0 && moved.findings == [refused])
        let wrapped = try await found(
            "<c r=\"B40\"/>",
            "<mc:AlternateContent><mc:Fallback><c r=\"B40\"/></mc:Fallback></mc:AlternateContent>")
        #expect(wrapped.offered == 0 && wrapped.findings.isEmpty && wrapped.analysis.contains(refused))
    }

    /// More patches than a write may hold: the sheet is left alone, and said.
    @Test func tooManyPatches() async throws {
        let rows = "\(data)<row r=\"2\"><c r=\"A2\"/> <c r=\"B2\"/> <c r=\"C2\"/></row>"
        for (limit, isOffered) in [(3, true), (2, false)] {
            try await withBook(sheet: "<sheetData>\(rows)<row r=\"3\" ht=\"5\"/></sheetData>") { book in
                // the row goes as one patch unless something in it stays
                let output = try await book.propose()
                #expect(output.opportunities.count == 1)
            }
            let kept = rows.replacingOccurrences(of: "<row r=\"2\">", with: "<row r=\"2\" ht=\"5\">")
            try await withBook(sheet: "<sheetData>\(kept)</sheetData>") { book in
                let tallies = try await RangeTallies.load(from: book.package, context: book.context, patchLimit: limit)
                #expect(tallies.sheets.count == (isOffered ? 1 : 0))
                #expect(tallies.skipped.map(\.reason) == (isOffered ? [] : [.unexpectedMarkup]))
                let output = try await book.propose()  // the same tallies
                #expect(output.opportunities.count == (isOffered ? 1 : 0))
                #expect(codes(output) == (isOffered ? [] : ["RANGE-001.unreadableSheet"]))
            }
        }
    }

    @Test func nothingToRemove() async throws {
        for sheet in ["<sheetData>\(data)</sheetData>", "<sheetData/>"] {
            try await withBook(sheet: sheet) { book in
                let output = try await book.propose()
                #expect(output.opportunities.isEmpty && output.findings.isEmpty)
            }
        }
    }

    @Test func limitsAreAskedLast() async throws {
        let book = try await Book(Fixtures.url("RANGE-001/pos_tail_rows.xlsx"))
        #expect(try await book.propose().opportunities.count == 1)
        await #expect(throws: AnalysisMemoError.limitExceeded) {
            try await book.context.memo.value(
                for: MemoKey<Int>("test"), cost: { _ in MemoCost(rules: MemoCost.bookLimit.rules + 1) }, compute: { 1 })
        }
        // the reason is said here too: the report of an optimization does not hold the findings of A-05
        let output = try await book.propose()
        #expect(output.opportunities.isEmpty)
        #expect(codes(output) == ["RANGE-001.limitExceeded"])
        #expect(arguments(output, "RANGE-001.limitExceeded") == [[.literal("rules")]])
    }

    @Test func cancellationIsNotARefusal() async throws {
        let book = try await Book(Fixtures.url("RANGE-001/pos_tail_rows.xlsx"))
        let task = Task {
            while !Task.isCancelled { await Task.yield() }
            return try await book.propose()
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        // and nothing of it is remembered
        #expect(try await book.propose().opportunities.count == 1)
    }
}

// MARK: - for RANGE-002

@Suite struct RangeTalliesTests {
    /// The figures of RANGE-002 come with the same reading, for every fixture of it.
    @Test func linesOfTheFixtures() async throws {
        var compared = 0
        for (file, expected) in try expectations("RANGE-002") {
            guard let alone = expected["alone"], let both = expected["both"] else { continue }
            let book = try await Book(Fixtures.url("RANGE-002/\(file)"))
            let tallies = try await RangeTallies.load(from: book.package, context: book.context)
            #expect(!tallies.isBlocked && tallies.skipped.isEmpty, "\(file)")
            let tally = tallies.sheets.first?.tally ?? SheetTally()
            func count(_ value: JSONValue, _ key: String) -> Int64 { Int64(value[key]?.array?.count ?? 0) }
            let expectedCounts = LineStyleCounts(
                rows: count(alone, "rows"), columns: count(alone, "cols"), removedColumns: count(alone, "colsDropped"),
                removedRowsAlone: count(alone, "rowsRemoved"), removedRowsWithCells: count(both, "rowsRemoved"))
            #expect(tally.lineCounts == expectedCounts, "\(file)")
            #expect(tally.cells == count(both, "removedCells"), "\(file)")
            compared += 1
        }
        #expect(compared >= 15)
    }

    /// Validation nobody can read stops RANGE-002 only.
    @Test func unreadableInput() async throws {
        let rows = "\(data)\(tail)<row r=\"3\" s=\"0\" customFormat=\"1\"/>"
        for (rest, isPossible) in [
            ("", true), ("<dataValidations><dataValidation sqref=\"?\"/></dataValidations>", false),
        ] {
            try await withBook(sheet: "<sheetData>\(rows)</sheetData>\(rest)") { book in
                let sheet = try #require(
                    try await RangeTallies.load(from: book.package, context: book.context).sheets.first)
                #expect((sheet.input != nil) == isPossible)
                #expect(sheet.tally.styledRows == (isPossible ? 1 : 0))
                #expect(sheet.tally.cells == 1)
                let edit = try #require(edits(try await book.propose())[sheet1])
                #expect(try await book.differences(sheet1, edit) == [])
            }
        }
    }
}
