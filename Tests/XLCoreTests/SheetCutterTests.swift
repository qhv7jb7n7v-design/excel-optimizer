import Crypto
import Foundation
import Testing

@testable import XLCore
@testable import XLPackage

// MARK: - helpers

private let mainNamespace = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
private let relationshipsNamespace = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
private let descentNamespace = "http://schemas.microsoft.com/office/spreadsheetml/2009/9/ac"

private func sheet(_ body: String) -> [UInt8] {
    Array(
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <worksheet xmlns="\(mainNamespace)" xmlns:r="\(relationshipsNamespace)" xmlns:x14ac="\(descentNamespace)">\
        \(body)</worksheet>
        """.utf8)
}

/// Data in A1; styles 0, 1 and 3 look alike, 2 is filled, 4 and 5 are unknown.
private func basis(
    row: Int = 1, column: Int = 1, classes: [UInt32] = [0, 0, 1, 0, .max, .max], keep: [KeepArea] = []
) -> SheetBasis {
    SheetBasis(boundary: DataBoundary(maxRow: row, maxColumn: column), styleClasses: classes, keep: keep)
}

private enum Choice: CaseIterable { case cells, lines, both }

extension SheetTally.PatchCounts {
    fileprivate subscript(choice: Choice) -> Int {
        switch choice {
        case .cells: cells
        case .lines: lines
        case .both: together
        }
    }
}

/// SplitMix64: the same sheets on every run.
private struct Numbers: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }

    mutating func pick(_ options: String...) -> String { options.randomElement(using: &self) ?? "" }
}

/// Data in A1.
private let firstRow = "<row r=\"1\"><c r=\"A1\"><v>1</v></c></row>"

/// The edit the analysis would plan: the counts come from the counting mode.
private func plan(
    _ basis: SheetBasis, input: [CellArea], _ choice: Choice, _ tally: SheetTally, elements: [XMLEdit] = []
) -> SheetEdit {
    let cells = CellTrim(expected: tally.cellCounts, clearsSheetWithoutData: basis.boundary.maxRow == 0)
    return SheetEdit(
        elements: elements, basis: basis, cells: choice == .lines ? nil : cells,
        lines: choice == .cells ? nil : LineStyleTrim(input: input, expected: tally.lineCounts))
}

private func drain(_ source: some ByteSource, _ body: (UnsafeRawBufferPointer) -> Void) throws {
    var buffer = [UInt8](repeating: 0, count: 64 << 10)
    while true {
        let count = try buffer.withUnsafeMutableBytes { try source.read(into: $0) }
        if count == 0 { return }
        buffer.withUnsafeBytes { body(UnsafeRawBufferPointer(rebasing: $0[..<count])) }
    }
}

private func apply(_ cut: SheetCut, to source: some ByteSource) throws -> [UInt8] {
    var result: [UInt8] = []
    try drain(PatchedSource(source, patches: cut.patches)) { result.append(contentsOf: $0) }
    return result
}

private func count(
    _ bytes: [UInt8], _ basis: SheetBasis, input: [CellArea]? = []
) throws(SheetCutError) -> SheetTally {
    try SheetCutter.count(basis: basis, input: input, in: MemoryByteSource(bytes), limits: ReadLimits())
}

/// Counts, plans and cuts.
private func cut(
    _ body: String, _ choice: Choice, _ basis: SheetBasis = basis(), input: [CellArea] = []
) throws -> String {
    let bytes = sheet(body)
    let tally = try count(bytes, basis, input: input)
    let found = try SheetCutter.locate(
        plan(basis, input: input, choice, tally), in: MemoryByteSource(bytes), limits: ReadLimits())
    let text = String(decoding: try apply(found, to: MemoryByteSource(bytes)), as: UTF8.self)
    let start = try #require(text.range(of: "x14ac=\"\(descentNamespace)\">")).upperBound
    return String(text[start...].dropLast("</worksheet>".count))
}

private func failure(_ body: String, _ basis: SheetBasis = basis()) -> SheetCutError? {
    do throws(SheetCutError) {
        _ = try count(sheet(body), basis)
        return nil
    } catch {
        return error
    }
}

private func openPackage(_ url: URL) throws -> ZipPackage {
    let limits = ReadLimits()
    let file = try ReadOnlyFile(url: url)
    return ZipPackage(
        file: file, index: try ZipArchiveReader.read(file, limits: limits), limits: limits,
        budget: DecompressionBudget(limit: limits.maxTotalUncompressedBytes))
}

// MARK: - the reference of the techcards

/// One sheet of a workbook as `Tools/range001_measure.py` and `range002_measure.py` see it: what the analysis
/// would put into the plan, and the three results.
private struct ReferenceSheet: Decodable, CustomTestStringConvertible, Sendable {
    struct Result: Decodable, Sendable {
        let sha256: String
        let cutBytes: Int64
        let cells, rows, styledRows, styledColumns, removedColumns: Int64
        let changesDimension: Bool
        let dimension: String?
        let keptCells, keptRows, keptColumns: [String: Int64]
    }
    let file, part: String
    let maxRow, maxColumn: Int
    /// Visible keys, `nil` = unknown.
    let keys: [[String]?]
    /// Number of the face, 0 is the base font, hundredths of a point, the manner, 1 = lower; `nil` = unknown.
    let fonts: [[UInt32]?]
    let keep: [Area]
    let input: [Area]
    let cells, lines, both: Result

    struct Area: Decodable, Sendable {
        let rows, columns: [Int]
        let reason: String
        var area: CellArea {
            CellArea(firstRow: rows[0], firstColumn: columns[0], lastRow: rows[1], lastColumn: columns[1])
        }
    }

    var testDescription: String { "\(URL(filePath: file).lastPathComponent) \(part)" }

    var basis: SheetBasis {
        var numbers: [[String]: UInt32] = [:]
        let classes = keys.map { key -> UInt32 in
            guard let key else { return .max }
            if let number = numbers[key] { return number }
            numbers[key] = UInt32(numbers.count)
            return UInt32(numbers.count - 1)
        }
        return SheetBasis(
            boundary: DataBoundary(maxRow: maxRow, maxColumn: maxColumn), styleClasses: classes,
            fonts: fonts.map { font in
                guard let font else { return .unknown }
                return font[3] == 1 ? .lower(font[1]) : StyleFont(face: font[0], size: font[1], manner: font[2])
            },
            keep: keep.compactMap { area in
                KeptReason(rawValue: area.reason).map { KeepArea(area: area.area, reason: $0) }
            }, merged: keep.filter { $0.reason == "merge" && $0.rows[0] < $0.rows[1] }.map(\.area))
    }

    func result(_ choice: Choice) -> Result {
        switch choice {
        case .cells: cells
        case .lines: lines
        // the script corrects an inexact `dimension` of a sheet that loses no cell; RANGE-002 leaves it (design 4.1)
        case .both: cells.cells == 0 ? lines : both
        }
    }

    /// `VisibleStyles.whyKept`, from the keys of the reference.
    func why(_ kept: SheetTally.KeptStyle) -> String {
        guard keys.indices.contains(kept.style), keys.indices.contains(kept.fallback), let own = keys[kept.style],
            let other = keys[kept.fallback]
        else { return "unknownStyle" }
        for (index, reason) in ["fill", "border", "alignment"].enumerated() where own[index] != other[index] {
            return reason
        }
        return own[3...4] == other[3...4] ? "pivot" : "protection"
    }

    func reasons(_ kept: SheetTally.Kept) -> [String: Int64] {
        var result: [String: Int64] = [:]
        for (reason, count) in kept.reasons { result[reason.rawValue, default: 0] += count }
        for style in kept.styles { result[why(style), default: 0] += style.count }
        if kept.input > 0 { result["validation"] = kept.input }
        if kept.crossesData > 0 { result["crossesData"] = kept.crossesData }
        return result
    }
}

private enum Reference {
    static let repository = Fixtures.root.deletingLastPathComponent().deletingLastPathComponent()

    /// Reads only. Prints one JSON object per line; no texts of the workbook.
    static let script = """
        import collections, hashlib, json, sys, zlib
        sys.path.insert(0, sys.argv[1])
        import range001_measure as R
        import range002_measure as L
        limit = int(sys.argv[2])
        def count(pairs): return dict(collections.Counter(why for _, why in pairs))
        def fonts(styles):
            faces, manners = {}, {"": 0}
            return [None if f is R.NO_FONT else [0, 0, 0, 0] if f == R.QUIET
                    else [0, round(f[1] * 100), 0, 1] if f[0] == "lower"
                    else [0 if f[0] == ("base",) else faces.setdefault(f[0], len(faces) + 1), round(f[1] * 100),
                          manners.setdefault(f[2], len(manners)), 0] for f in styles.fonts]
        def area(r): return {"rows": [r[0], r[2]], "columns": [r[1], r[3]], "reason": r[4]}
        def result(pkg, name, sc, d, lines):
            h = hashlib.sha256()
            for chunk in R.trimmed_chunks(pkg, name, d, sc): h.update(chunk)
            lines = lines or {}
            cols = lines.get("cols", [])
            return {"sha256": h.hexdigest(), "cutBytes": sum(b - a for a, b in d["cuts"]),
                    "cells": len(d["removedCells"]), "rows": len(d["removedRows"]),
                    "styledRows": len(lines.get("rows", [])), "styledColumns": len(cols),
                    "removedColumns": len(lines.get("colsDropped", [])),
                    "changesDimension": bool(d["cuts"]) and d["oldDimension"] is not None
                                        and d["oldDimension"] != d["newDimension"],
                    "dimension": d["newDimension"], "keptCells": count(d["keptCells"]),
                    "keptRows": count(lines.get("rowsKept", [])), "keptColumns": count(lines.get("colsKept", []))}
        for path in sys.argv[3:]:
            try:
                pkg = R.P.Package(path)
                if pkg.is_xlsb(): continue
                flags, styles = R.workbook_flags(pkg), R.styles_of(pkg)
                scans = {}
                for sheet in R.sheets_of(pkg):
                    name = pkg.parts_ci[sheet.lower()]
                    if pkg.by_name[name].usize <= limit: scans[name] = R.scan_sheet(pkg, name)
                reads = R.protected_by_formulas(pkg, flags, scans) or {}
            except (ValueError, KeyError, zlib.error):
                continue
            for name, sc in scans.items():
                extra = reads.get(name, ())
                try:
                    only = R.decide_sheet(pkg, name, styles, sc, True, extra, no_data=not sc["maxR"])
                    alone = L.decide(pkg, name, styles, sc, extra)
                    both = L.decide(pkg, name, styles, sc, extra, True, not sc["maxR"])
                    out = {"cells": result(pkg, name, sc, only, None),
                           "lines": result(pkg, name, sc, alone["_decision"], alone),
                           "both": result(pkg, name, sc, both["_decision"], both)}
                except (ValueError, zlib.error):
                    continue
                keep = sc["frame"]["protected"] + R.side_refs(pkg, name) + list(extra)
                keys = [None if k is None else [str(x) for x in k] for k in styles.keys] or [["", "", "False", "True", "False", "False"]]
                out.update(file=path, part=name, maxRow=sc["maxR"], maxColumn=sc["maxC"], keys=keys, fonts=fonts(styles),
                           keep=[area(r) for r in keep], input=[area(r + ("validation",)) for r in sc["frame"]["dv"]])
                print(json.dumps(out), flush=True)
        """

    static func sheets(_ files: [URL], limit: Int = 1 << 40) -> [ReferenceSheet]? {
        let (status, output) = ExecutorReferenceTests.python(
            ["python3", "-I", "-c", script, repository.appending(path: "Tools").path, String(limit)]
                + files.map(\.path),
            input: Data())
        guard status == 0 else { return nil }
        return try? output.split(separator: UInt8(ascii: "\n")).map {
            try JSONDecoder().decode(ReferenceSheet.self, from: Data($0))
        }
    }

    /// nil when Python cannot run here.
    static let fixtures: [ReferenceSheet]? = {
        let files = ["RANGE-001", "RANGE-002"].flatMap { (try? Fixtures.files($0)) ?? [] }
        return sheets(files.filter { ["xlsx", "xlsm"].contains($0.pathExtension) })
    }()

    /// The differences between the cutter and the reference on one sheet, empty if there are none.
    static func differences(_ sheet: ReferenceSheet) throws -> [String] {
        let package = try openPackage(URL(filePath: sheet.file))
        let part = PartName(rawValue: "/" + sheet.part)
        let limits = ReadLimits()
        let basis = sheet.basis
        let input = sheet.input.map(\.area)
        var found: [String] = []
        func compare<Value: Equatable>(_ what: String, _ own: Value, _ other: Value) {
            if own != other { found.append("\(what): \(own), reference \(other)") }
        }
        if basis.keep.count != sheet.keep.count { found.append("unknown reason of an area") }
        let tally = try SheetCutter.count(basis: basis, input: input, in: try package.stream(part), limits: limits)
        compare("cells", tally.cellCounts, CellTrimCounts(cells: sheet.cells.cells, rows: sheet.cells.rows))
        compare(
            "lines", tally.lineCounts,
            LineStyleCounts(
                rows: sheet.lines.styledRows, columns: sheet.lines.styledColumns,
                removedColumns: sheet.lines.removedColumns, removedRowsAlone: sheet.lines.rows,
                removedRowsWithCells: sheet.both.rows))
        compare("cell bytes", tally.cellBytes, sheet.cells.cutBytes)
        compare("line bytes", tally.lineBytesAlone, sheet.lines.cutBytes)
        compare("all bytes", tally.cellBytes + tally.lineBytesTogether, sheet.both.cutBytes)
        compare("kept cells", sheet.reasons(tally.keptCells), sheet.cells.keptCells)
        compare("kept rows", sheet.reasons(tally.keptRows), sheet.lines.keptRows)
        compare("kept columns", sheet.reasons(tally.keptColumns), sheet.lines.keptColumns)
        // without RANGE-002 in the edit its rows and columns are not looked at
        let cellsOnly = try SheetCutter.count(basis: basis, input: nil, in: try package.stream(part), limits: limits)
        compare("cells without lines", cellsOnly.cellCounts, tally.cellCounts)
        for choice in Choice.allCases {
            let cut = try SheetCutter.locate(
                plan(basis, input: input, choice, tally), in: try package.stream(part), limits: limits)
            if cut.tally != (choice == .cells ? cellsOnly : tally) { found.append("\(choice): another tally") }
            compare("\(choice) patches", cut.patches.patches.count, tally.patches[choice])
            var hash = SHA256()
            try drain(PatchedSource(try package.stream(part), patches: cut.patches)) { hash.update(bufferPointer: $0) }
            compare(
                "\(choice) result", hash.finalize().map { String(format: "%02x", $0) }.joined(),
                sheet.result(choice).sha256)
        }
        return found
    }
}

@Suite struct SheetCutterReferenceTests {
    @Test(.enabled(if: Reference.fixtures != nil, "python3 is not available"))
    func fixturesGiveTheBytesOfTheReference() throws {
        let sheets = try #require(Reference.fixtures)
        #expect(sheets.count >= 45)
        #expect(sheets.contains { $0.cells.cells > 0 && $0.cells.changesDimension })
        #expect(sheets.contains { $0.lines.removedColumns > 0 })
        for sheet in sheets {
            let found = try Reference.differences(sheet)
            #expect(found.isEmpty, "\(sheet.testDescription): \(found.joined(separator: "; "))")
        }
    }

    /// The numbers written down in `expected.json`, so that a mistake common to the code and the script would show.
    @Test(.enabled(if: Reference.fixtures != nil, "python3 is not available"))
    func fixturesGiveTheExpectedCounts() throws {
        struct Cells: Decodable {
            struct Sheet: Decodable {
                let removedCells: [String]
                let removedRows: [Int]
                let newDimension: String?
            }
            let sheets: [String: Sheet]?
            /// What `RANGE-001.noData` takes, of the sheets without data.
            let noData: [String: Sheet]?
        }
        let expected = try JSONDecoder().decode(
            [String: Cells].self, from: Data(contentsOf: Fixtures.url("RANGE-001/expected.json")))
        var compared = 0
        for sheet in try #require(Reference.fixtures) where sheet.file.contains("RANGE-001") {
            let name = URL(filePath: sheet.file).lastPathComponent
            guard let wanted = expected[name]?.noData?[sheet.part] ?? expected[name]?.sheets?[sheet.part] else {
                continue
            }
            let tally = try SheetCutter.count(
                basis: sheet.basis, input: nil,
                in: try openPackage(URL(filePath: sheet.file))
                    .stream(PartName(rawValue: "/" + sheet.part)), limits: ReadLimits())
            #expect(tally.cells == wanted.removedCells.count, "\(name)")
            #expect(tally.cellRows == wanted.removedRows.count, "\(name)")
            #expect(tally.lineCounts.rows == 0 && tally.lineBytesTogether == 0, "\(name)")
            compared += 1
        }
        #expect(compared >= 25)
    }

    /// Real workbooks: XLOPT_RANGE_BOOKS is a file with one path per line. Prints numbers only.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["XLOPT_RANGE_BOOKS"] != nil))
    func realBooksGiveTheBytesOfTheReference() async throws {
        let list = try #require(ProcessInfo.processInfo.environment["XLOPT_RANGE_BOOKS"])
        let files = try String(contentsOfFile: list, encoding: .utf8).split(separator: "\n").map {
            URL(filePath: String($0))
        }
        let totals = await withTaskGroup(of: (Int, Int, Int64, [String]).self) { group in
            var next = files.makeIterator()
            func start(_ file: URL) {
                group.addTask {
                    guard let sheets = Reference.sheets([file], limit: 60 << 20) else { return (0, 0, 0, ["python"]) }
                    var problems: [String] = []
                    var refused = 0
                    var cells: Int64 = 0
                    for (index, sheet) in sheets.enumerated() {
                        cells += sheet.cells.cells
                        do {
                            let found = try Reference.differences(sheet)
                            if !found.isEmpty {
                                problems.append("\(file.lastPathComponent) #\(index): \(found.map { $0.prefix(160) })")
                            }
                        } catch {
                            refused += 1
                            problems.append("\(file.lastPathComponent) #\(index) refused: \(error)")
                        }
                    }
                    return (sheets.count, refused, cells, problems)
                }
            }
            for _ in 0..<4 { if let file = next.next() { start(file) } }
            var total = (0, 0, Int64(0), [String]())
            for await part in group {
                total = (total.0 + part.0, total.1 + part.1, total.2 + part.2, total.3 + part.3)
                if let file = next.next() { start(file) }
            }
            return total
        }
        print("BOOKS \(files.count), sheets \(totals.0), refused \(totals.1), cells \(totals.2)")
        for problem in totals.3 { print("BOOKS", problem) }
        #expect(totals.0 > 0)
    }
}

// MARK: - the rules

@Suite struct SheetCutterRuleTests {
    private static let data = "<row r=\"1\"><c r=\"A1\"><v>1</v></c></row>"

    @Test func aSheetWithoutChangesKeepsEveryByte() throws {
        let body =
            "<dimension ref=\"A1:Z99\"/><sheetFormatPr defaultRowHeight=\"15\"/><sheetData>\(Self.data)<row r=\"2\"/></sheetData>"
        for choice in Choice.allCases { #expect(try cut(body, choice) == body) }
        let tally = try count(sheet(body), basis())
        #expect(tally.cellCounts == CellTrimCounts(cells: 0, rows: 0))
        #expect(tally.cellBytes == 0 && tally.lineBytesTogether == 0)
    }

    @Test func neighbouringCellsAndRowsAreOnePatch() throws {
        let rows = (2...500).map { "<row r=\"\($0)\"><c r=\"A\($0)\" s=\"1\"/><c r=\"B\($0)\"></c></row>" }.joined()
        let bytes = sheet("<sheetFormatPr defaultRowHeight=\"15\"/><sheetData>\(Self.data)\(rows)</sheetData>")
        let tally = try count(bytes, basis())
        #expect(tally.cellCounts == CellTrimCounts(cells: 998, rows: 499))
        #expect(tally.cellBytes == Int64(rows.utf8.count))
        let found = try SheetCutter.locate(
            plan(basis(), input: [], .cells, tally), in: MemoryByteSource(bytes), limits: ReadLimits())
        #expect(found.patches.patches.count == 1)
    }

    /// What stands between or inside the cells is not white space: it stays, and the row with it.
    @Test(
        arguments: [
            ("<row r=\"3\"><c r=\"A3\"/><!-- x --></row>", "<row r=\"3\"><!-- x --></row>"),
            ("<row r=\"3\"><!-- x --><c r=\"A3\"/></row>", "<row r=\"3\"><!-- x --></row>"),
            ("<row r=\"3\"><c r=\"A3\"/>x<c r=\"B3\"/></row>", "<row r=\"3\">x</row>"),
            ("<row r=\"3\"><c r=\"A3\">x</c></row>", "<row r=\"3\"><c r=\"A3\">x</c></row>"),
            ("<row r=\"3\"><c r=\"A3\"> \n</c>\n</row>", ""),
            ("<row r=\"3\" ht=\"30\"><c r=\"A3\"/></row>", "<row r=\"3\" ht=\"30\"></row>"),
            ("<row r=\"3\" s=\"1\"><c r=\"A3\"/></row>", "<row r=\"3\" s=\"1\"></row>"),
            ("<row r=\"3\" xmlns:z=\"z\"><c r=\"A3\"/></row>", "<row r=\"3\" xmlns:z=\"z\"></row>"),
            ("<row r=\"3\" spans=\"1:1\" x14ac:dyDescent=\"0.25\"><c r=\"A3\"/></row>", ""),
            (
                "<row r=\"3\" x14ac:dyDescent=\"0.3\"><c r=\"A3\"/></row>",
                "<row r=\"3\" x14ac:dyDescent=\"0.3\"></row>"
            ),
            (
                "<row r=\"3\" x14ac:dyDescent=\"0.25\" xmlns:x14ac=\"urn:y\"><c r=\"A3\"/></row>",
                "<row r=\"3\" x14ac:dyDescent=\"0.25\" xmlns:x14ac=\"urn:y\"></row>"
            ),
            ("<row r=\"3\"><c r=\"A3\" s=\"x\"/></row>", "<row r=\"3\"><c r=\"A3\" s=\"x\"/></row>"),
            ("<row r=\"3\"><c r=\"A3\" s=\"4\"/><c r=\"B3\" s=\"99\"/></row>", nil),
        ] as [(String, String?)])
    func aRowGoesOnlyWhenNothingIsLeft(row: String, expected: String?) throws {
        let frame = "<sheetFormatPr defaultRowHeight=\"15\" x14ac:dyDescent=\"0.25\"/><sheetData>\(Self.data)"
        #expect(try cut(frame + row + "</sheetData>", .cells) == frame + (expected ?? row) + "</sheetData>")
    }

    /// The default is known by the namespace of its name, not by the prefix: another name keeps the row.
    @Test(arguments: [
        ("x14ac:dyDescent", "", "", true), ("b:dyDescent", " xmlns:b=\"urn:y\"", "", false),
        ("dyDescent", "", "", false), ("b:dyDescent", " xmlns:b=\"\(descentNamespace)\"", "", false),
        ("x14ac:dyDescent", " xmlns:x14ac=\"urn:y\"", "", false),
        ("x14ac:dyDescent", "", " xmlns:x14ac=\"urn:y\"", false),
    ])
    func theDefaultOfTheRowsIsKnownByItsNamespace(name: String, format: String, data: String, goes: Bool) throws {
        let frame = "<sheetFormatPr\(format) \(name)=\"0.25\"/><sheetData\(data)>\(Self.data)"
        let row = "<row r=\"3\" x14ac:dyDescent=\"0.25\">"
        #expect(
            try cut("\(frame)\(row)<c r=\"A3\"/></row></sheetData>", .cells)
                == frame + (goes ? "" : row + "</row>") + "</sheetData>")
    }

    @Test(arguments: ["zeroHeight=\"1\"", "thickTop=\"true\"", "thickBottom=\"yes\""])
    func rowsStayWhenMissingOnesLookDifferent(attribute: String) throws {
        let frame = "<sheetFormatPr \(attribute)/><sheetData>\(Self.data)"
        #expect(
            try cut(frame + "<row r=\"3\"><c r=\"A3\"/></row></sheetData>", .cells)
                == frame + "<row r=\"3\"></row></sheetData>")
    }

    @Test func unknownStylesStay() throws {
        // what style 4 shows without a cell is not known, a column of style 4 or not
        let columns = "<cols><col min=\"2\" max=\"2\" style=\"4\"/></cols>"
        let body =
            "<sheetFormatPr defaultRowHeight=\"15\"/>\(columns)<sheetData>\(Self.data)<row r=\"2\"><c r=\"B2\" s=\"4\"/></row></sheetData>"
        #expect(try cut(body, .cells) == body)
        #expect(
            try count(sheet(body), basis()).keptCells.styles == [
                SheetTally.KeptStyle(style: 4, fallback: 4, count: 1)
            ])
        let other = body.replacingOccurrences(of: "s=\"4\"/></row>", with: "s=\"5\"/></row>")
        #expect(try cut(other, .cells) == other)
        #expect(
            try count(sheet(other), basis()).keptCells.styles == [
                SheetTally.KeptStyle(style: 5, fallback: 4, count: 1)
            ])
    }

    @Test func theShellOfARowOnlyBothRemoveBelongsToTheLines() throws {
        let row = "<row r=\"3\" s=\"1\" customFormat=\"1\"><c r=\"A3\" s=\"1\"/></row>"
        let body = "<sheetFormatPr defaultRowHeight=\"15\"/><sheetData>\(Self.data)\(row)</sheetData>"
        #expect(try cut(body, .cells) == body.replacingOccurrences(of: "<c r=\"A3\" s=\"1\"/>", with: ""))
        #expect(
            try cut(body, .lines) == body.replacingOccurrences(of: " s=\"1\" customFormat=\"1\"", with: ""))
        #expect(try cut(body, .both) == "<sheetFormatPr defaultRowHeight=\"15\"/><sheetData>\(Self.data)</sheetData>")
        let tally = try count(sheet(body), basis())
        let cell = Int64("<c r=\"A3\" s=\"1\"/>".utf8.count)
        #expect(tally.cellBytes == cell)
        #expect(tally.lineBytesAlone == Int64(" s=\"1\" customFormat=\"1\"".utf8.count))
        #expect(tally.lineBytesTogether == Int64(row.utf8.count) - cell)
        #expect(tally.lineCounts.removedRowsAlone == 0 && tally.lineCounts.removedRowsWithCells == 1)
    }

    @Test(
        arguments: [
            // every `col` goes, and `cols` with them
            (
                "<cols><col min=\"3\" max=\"4\" width=\"9\" style=\"1\"/> <col min=\"5\" max=\"5\" width=\"9\" style=\"3\"/></cols>",
                ""
            ),
            // a comment is not ours to remove
            (
                "<cols><!-- x --><col min=\"3\" max=\"4\" width=\"9\" style=\"1\"/></cols>",
                "<cols><!-- x --><col min=\"3\" max=\"4\" width=\"9\"/></cols>"
            ),
            (
                "<cols><col min=\"1\" max=\"1\" width=\"5\"/><col min=\"3\" max=\"4\" width=\"9\" style=\"1\"/></cols>",
                "<cols><col min=\"1\" max=\"1\" width=\"5\"/></cols>"
            ),
            (
                "<cols><col min=\"3\" max=\"4\" width=\"5\" style='1' hidden=\"1\"/></cols>",
                "<cols><col min=\"3\" max=\"4\" width=\"5\" hidden=\"1\"/></cols>"
            ),
            // Excel shows no column that has a `col` without a width, and one without a `col`
            ("<cols><col min=\"3\" max=\"4\" style=\"1\"/></cols>", nil),
            ("<cols><col min=\"3\" max=\"4\" style=\"1\" customWidth=\"1\"/></cols>", nil),
            // the data and the tail in one element
            ("<cols><col min=\"1\" max=\"4\" style=\"1\"/></cols>", nil),
            // two elements `cols` are allowed
            (
                "<cols><col min=\"1\" max=\"1\" width=\"5\"/></cols><cols><col min=\"3\" max=\"3\" width=\"9\" style=\"1\"/></cols>",
                "<cols><col min=\"1\" max=\"1\" width=\"5\"/></cols>"
            ),
        ] as [(String, String?)])
    func columnsLoseTheirStyle(columns: String, expected: String?) throws {
        let start = "<sheetFormatPr defaultColWidth=\"9\"/>"
        let end = "<sheetData>\(Self.data)</sheetData>"
        #expect(try cut(start + columns + end, .lines) == start + (expected ?? columns) + end)
        #expect(try cut(start + columns + end, .cells) == start + columns + end)
    }

    @Test func areasKeepCellsRowsAndColumns() throws {
        func area(_ row: Int, _ column: Int, _ lastRow: Int, _ lastColumn: Int) -> CellArea {
            CellArea(firstRow: row, firstColumn: column, lastRow: lastRow, lastColumn: lastColumn)
        }
        let keep = [
            KeepArea(area: area(3, 2, 5, 3), reason: .merge), KeepArea(area: area(4, 2, 9, 2), reason: .table),
            KeepArea(area: area(1, 1, 1, 1), reason: .comment),
        ]
        let rows = (2...10).map { row in
            "<row r=\"\(row)\" s=\"1\" customFormat=\"1\"><c r=\"A\(row)\" s=\"1\"/><c r=\"B\(row)\" s=\"1\"/></row>"
        }.joined()
        let columns =
            "<cols><col min=\"3\" max=\"3\" width=\"9\" style=\"1\"/><col min=\"5\" max=\"5\" width=\"9\" style=\"1\"/></cols>"
        let tally = try count(
            sheet("<sheetFormatPr defaultRowHeight=\"15\"/>\(columns)<sheetData>\(Self.data)\(rows)</sheetData>"),
            basis(keep: keep),
            input: [area(10, 5, 10, 5)])
        // B3:B5 by the merge, B6:B9 by the table that began inside it
        #expect(tally.keptCells.reasons == [.merge: 3, .table: 4])
        #expect(tally.cells == 11)
        #expect(tally.keptRows.reasons == [.merge: 3, .table: 4])
        #expect(tally.keptRows.input == 1)
        #expect(tally.styledRows == 1)  // row 2
        #expect(tally.keptColumns.reasons == [.merge: 1] && tally.keptColumns.input == 1)
        #expect(tally.usedArea == area(1, 1, 9, 2))
        // the order in the plan does not matter
        #expect(
            try count(
                sheet("<sheetFormatPr defaultRowHeight=\"15\"/>\(columns)<sheetData>\(Self.data)\(rows)</sheetData>"),
                basis(keep: keep.reversed()),
                input: [area(10, 5, 10, 5)]) == tally)
    }

    @Test func pageSetupIsCutInTheSamePass() throws {
        let id = XMLName(.officeRelationships, "id")
        func edit(_ expected: Int) -> XMLEdit {
            XMLEdit(
                selector: .pageSetup(relationshipIds: ["rId1"]), removal: .attribute(id), expectedMatches: expected)
        }
        let start = "<sheetFormatPr defaultRowHeight=\"15\"/><sheetData>\(Self.data)"
        let bytes = sheet("\(start)<row r=\"2\"><c r=\"A2\"/></row></sheetData><pageSetup scale=\"5\" r:id=\"rId1\"/>")
        let tally = try count(bytes, basis())
        let found = try SheetCutter.locate(
            plan(basis(), input: [], .both, tally, elements: [edit(1)]), in: MemoryByteSource(bytes),
            limits: ReadLimits())
        #expect(try apply(found, to: MemoryByteSource(bytes)) == sheet("\(start)</sheetData><pageSetup scale=\"5\"/>"))
        #expect(found.tally.elementBytes == [Int64(" r:id=\"rId1\"".utf8.count)])
        #expect(throws: SheetCutError.splice(.matchCount(edit: 0, expected: 2, found: 1))) {
            try SheetCutter.locate(
                plan(basis(), input: [], .both, tally, elements: [edit(2)]), in: MemoryByteSource(bytes),
                limits: ReadLimits())
        }
        // without a basis: the same cuts as `XMLSplice`, and the sheet is not judged
        let odd = sheet("<cols/><sheetData><row r=\"9\"/><row r=\"1\"/></sheetData><pageSetup r:id=\"rId1\"/>")
        let alone = try SheetCutter.locate(
            SheetEdit(elements: [edit(1)]), in: MemoryByteSource(odd), limits: ReadLimits())
        let ranges = try XMLSplice.locate([edit(1).spliceEdit], in: MemoryByteSource(odd), limits: ReadLimits())
        #expect(alone.patches.patches.map(\.range) == ranges.map { $0.offset..<$0.end })
        #expect(alone.patches.patches.count == 1)
    }
}

// MARK: - the number of patches

@Suite struct SheetCutterPatchCountTests {
    /// Columns, rows and cells with everything that joins patches or keeps them apart.
    private static func random(_ numbers: inout Numbers) -> String {
        var body = numbers.pick("", "<dimension ref=\"A1\"/>", "<dimension ref=\"A1:Z99\"/>")
        body += numbers.pick("", "<sheetFormatPr defaultColWidth=\"9\"/>")
        if Bool.random(using: &numbers) {
            body += "<cols>"
            for column in 1...4 {
                let style = numbers.pick("", " style=\"1\"", " style=\"2\"")
                body +=
                    "<col min=\"\(column)\" max=\"\(column)\"\(style)\(numbers.pick("", " width=\"9\"", " width=\"5\""))/>"
                body += numbers.pick("", " ")
            }
            body += "</cols>"
        }
        body += "<sheetData>"
        for row in 1...Int.random(in: 1...12, using: &numbers) {
            body += "<row r=\"\(row)\""
            body += numbers.pick(
                "", " s=\"1\" customFormat=\"1\"", " customFormat=\"1\" ht=\"5\" s=\"1\"",
                " s=\"2\" customFormat=\"1\"",
                " ht=\"9\"")
            body += ">"
            for column in ["A", "B", "C", "D"] where Bool.random(using: &numbers) {
                body += "<c r=\"\(column)\(row)\"\(numbers.pick("", " s=\"1\"", " s=\"2\"", " s=\"3\""))"
                body += numbers.pick("/>", "/>", "/>", "></c>", row < 5 ? "><v>1</v></c>" : "/>")
                body += numbers.pick("", "", " ")
            }
            body += "</row>" + numbers.pick("", "", "\n")
        }
        return body + "</sheetData>"
    }

    /// The boundary of the data, as pass 1 finds it.
    private static func boundary(_ bytes: [UInt8]) throws -> DataBoundary {
        let probe = BoundaryProbe()
        _ = try XMLReader(vocabulary: BoundaryProbe.vocabulary, limits: ReadLimits()).parse(
            MemoryByteSource(bytes), handler: probe)
        return DataBoundary(maxRow: probe.maxRow, maxColumn: probe.maxColumn)
    }

    /// The number the count gives is the number `locate` makes, for each choice.
    @Test func randomSheets() throws {
        var numbers = Numbers(state: 7)
        var differsFromSum = 0
        var seen: Set<Int> = []
        for _ in 0..<300 {
            let bytes = sheet(Self.random(&numbers))
            let found = try Self.boundary(bytes)
            let basis = basis(row: found.maxRow, column: found.maxColumn)
            let tally = try count(bytes, basis)
            for choice in Choice.allCases {
                let cut = try SheetCutter.locate(
                    plan(basis, input: [], choice, tally), in: MemoryByteSource(bytes), limits: ReadLimits())
                #expect(
                    cut.patches.patches.count == tally.patches[choice],
                    "\(choice) \(String(decoding: bytes, as: UTF8.self))")
                seen.insert(tally.patches[choice])
            }
            if tally.patches.together != tally.patches.cells + tally.patches.lines { differsFromSum += 1 }
        }
        #expect(differsFromSum > 20 && seen.count > 10, "\(differsFromSum) \(seen.count)")
    }

    /// Cells with white space between them are a patch each. The limit is the last number that goes, for the count
    /// and for `locate` alike.
    @Test func theLimit() throws {
        let row = "<row r=\"2\" ht=\"5\"><c r=\"A2\"/> <c r=\"B2\"/> <c r=\"C2\"/></row>"
        let lines = (3...6).map { "<row r=\"\($0)\" s=\"1\" customFormat=\"1\"/>\n" }.joined()
        let data = "<row r=\"1\"><c r=\"A1\"><v>1</v></c></row>"
        func attempt(_ rows: String, limit: Int, _ expected: SheetTally.PatchCounts, _ choice: Choice) throws {
            let bytes = sheet(
                "<dimension ref=\"A1:C2\"/><sheetFormatPr defaultRowHeight=\"15\"/><sheetData>\(data)\(rows)</sheetData>"
            )
            let tally = try count(bytes, basis())
            #expect(tally.patches == expected)
            func counted(_ limit: Int) throws {
                _ = try SheetCutter.count(
                    basis: basis(), input: [], in: MemoryByteSource(bytes), limits: ReadLimits(), patchLimit: limit)
            }
            func located(_ limit: Int) throws {
                _ = try SheetCutter.locate(
                    plan(basis(), input: [], choice, tally), in: MemoryByteSource(bytes), limits: ReadLimits(),
                    patchLimit: limit)
            }
            try counted(limit)
            try located(limit)
            #expect(throws: SheetCutError.tooManyPatches) { try counted(limit - 1) }
            #expect(throws: SheetCutError.tooManyPatches) { try located(limit - 1) }
        }
        func counts(_ cells: Int, _ lines: Int, _ together: Int) -> SheetTally.PatchCounts {
            var counts = SheetTally.PatchCounts()
            (counts.cells, counts.lines, counts.together) = (cells, lines, together)
            return counts
        }
        try attempt(row, limit: 4, counts(4, 0, 4), .cells)  // three cells and `dimension`
        try attempt(lines, limit: 4, counts(0, 4, 4), .lines)
        try attempt(row + lines, limit: 8, counts(4, 4, 8), .both)
    }

    @Test func withoutAnInputOnlyTheCellsAreCounted() throws {
        let bytes = sheet(
            "<sheetFormatPr defaultRowHeight=\"15\"/><sheetData><row r=\"1\"><c r=\"A1\"><v>1</v></c></row><row r=\"2\" s=\"1\" customFormat=\"1\"><c r=\"A2\"/></row>"
                + "</sheetData>")
        let tally = try count(bytes, basis(), input: nil)
        #expect(tally.patches.cells == 1 && tally.patches.lines == 0 && tally.patches.together == 0)
    }
}

// MARK: - refusals

@Suite struct SheetCutterRefusalTests {
    private static let body =
        "<sheetFormatPr defaultRowHeight=\"15\"/><sheetData><row r=\"1\"><c r=\"A1\"><v>1</v></c></row><row r=\"2\"><c r=\"A2\"/></row></sheetData>"

    @Test func otherCountsAreRefused() throws {
        let bytes = sheet(Self.body)
        func attempt(_ edit: SheetEdit) throws {
            _ = try SheetCutter.locate(edit, in: MemoryByteSource(bytes), limits: ReadLimits())
        }
        for counts in [CellTrimCounts(cells: 2, rows: 1), CellTrimCounts(cells: 1, rows: 0)] {
            #expect(throws: SheetCutError.countsDiffer) {
                try attempt(SheetEdit(basis: basis(), cells: CellTrim(expected: counts)))
            }
        }
        let lines = LineStyleCounts(
            rows: 0, columns: 0, removedColumns: 0, removedRowsAlone: 0, removedRowsWithCells: 0)
        #expect(throws: SheetCutError.countsDiffer) {  // both together would remove row 2
            try attempt(SheetEdit(basis: basis(), lines: LineStyleTrim(input: [], expected: lines)))
        }
        // the boundary of the plan is not that of the sheet: inside or outside of it
        for (row, column) in [(1, 2), (2, 1), (0, 0)] {
            #expect(throws: SheetCutError.countsDiffer) { try count(bytes, basis(row: row, column: column)) }
        }
        #expect(throws: SheetCutError.invalidEdit) {
            try attempt(SheetEdit(cells: CellTrim(expected: CellTrimCounts(cells: 1, rows: 1))))
        }
        #expect(throws: SheetCutError.invalidEdit) {
            try attempt(SheetEdit(formats: [FormatBlockEdit(block: 0, rules: 1, groups: [])]))
        }
    }

    @Test(arguments: [
        "<sheetData><row r=\"2\"/><row r=\"1\"/></sheetData>",
        "<sheetData><row r=\"1\"/><row r=\"1\"/></sheetData>",
        "<sheetData><row r=\"0\"/></sheetData>",
        "<sheetData><row r=\"x\"/></sheetData>",
        "<sheetData><row r=\"1048577\"/></sheetData>",
        "<sheetData><row r=\"1\"><c r=\"A2\"/></row></sheetData>",
        "<sheetData><row r=\"1\"><c r=\"B1\"/><c r=\"A1\"/></row></sheetData>",
        "<sheetData><row r=\"1\"><c r=\"\"/></row></sheetData>",
        "<sheetData><row r=\"1\"><c r=\"XFD1\"/><c/></row></sheetData>",
        "<sheetData><row r=\"1\"><x><c r=\"A1\"/></x><c/></row></sheetData>",
        "<sheetData><row r=\"1\"><x><c r=\"A1\"/></x></row></sheetData>",
        "<sheetData><row r=\"1\"><c r=\"A1\"><x><v>1</v></x></c></row></sheetData>",
        "<sheetData><c r=\"A1\"/></sheetData>",
        "<sheetData/><sheetData/>",
        "<sheetData/><cols><col min=\"1\" max=\"1\"/></cols>",
        "<cols><col min=\"1\" max=\"3\"/><col min=\"2\" max=\"2\"/></cols><sheetData/>",
        "<cols><col min=\"3\" max=\"1\"/></cols><sheetData/>",
        "<cols><col min=\"1\" max=\"1\" style=\"-1\"/></cols><sheetData/>",
        "<cols><x/></cols><sheetData/>",
        "<cols><col min=\"1\" max=\"1\"/></cols><sheetFormatPr/><sheetData/>",
        "<sheetData><row r=\"1\" s=\"&#51;\"/></sheetData>", "<dimension ref=\"&#65;1\"/><sheetData/>",
        "<sheetData><row r=\"00000000001\"/></sheetData>",
        "<cols><col min=\"00000000001\" max=\"1\"/></cols><sheetData/>",
        "<sheetFormatPr defaultColWidth=\"&#57;\"/><sheetData/>",
        "<cols><col min=\"1\" max=\"1\" style=\"&#51;\"/></cols><sheetData/>",
        "<dimension ref=\"A1\"/><dimension ref=\"A1\"/><sheetData/>",
    ])
    func unexpectedMarkupIsRefused(body: String) {
        #expect(failure(body, basis(row: 0, column: 0)) == .unexpectedMarkup)
    }

    /// What stays keeps its place: a cell or a row without `r` right after one that goes would take the place of it.
    /// The count refuses for any of the choices, `locate` for its own.
    @Test(
        arguments: [
            ("<row r=\"2\"><c r=\"A2\"/><c ph=\"1\"/></row>", [Choice.cells, .both]),
            ("<row r=\"2\"><c r=\"A2\"/><c/><c ph=\"1\"/></row>", [.cells, .both]),
            ("<row r=\"1048576\"><c/><c s=\"2\"/></row>", [.cells, .both]),
            ("<row r=\"2\"><c r=\"A2\"/></row><row ht=\"5\"/>", [.cells, .both]),
            ("<row r=\"2\"><c r=\"A2\"/></row><row><c ph=\"1\"/></row>", [.cells, .both]),
            ("<row r=\"2\"><c r=\"A2\"/></row><row/>", [.cells, .both]),
            ("<row r=\"2\" s=\"1\" customFormat=\"1\"/><row ht=\"5\"/>", [.lines, .both]),
            ("<row r=\"2\" s=\"1\" customFormat=\"1\"/><row s=\"2\" customFormat=\"1\"/>", [.lines, .both]),
            ("<row r=\"2\" s=\"1\" customFormat=\"1\"><c r=\"A2\"/></row><row ht=\"5\"/>", [.both]),
            ("<row r=\"2\"><c r=\"A2\"/></row><row s=\"1\" customFormat=\"1\"/>", [.cells]),
            ("<row r=\"2\" s=\"1\" customFormat=\"1\"/><row><c/></row>", [.lines]),
        ] as [(String, [Choice])])
    private func nothingMovesIntoTheGap(rows: String, refused: [Choice]) {
        let body = "<sheetFormatPr defaultRowHeight=\"15\"/><sheetData>\(firstRow)\(rows)</sheetData>"
        #expect(failure(body) == .unexpectedMarkup)
        for choice in Choice.allCases {
            // the counts do not fit: that comes last, after what the walk finds
            var tally = SheetTally()
            tally.cells = 99
            tally.rowsAlone = 99
            tally.rowsTogether = 99
            #expect(throws: refused.contains(choice) ? SheetCutError.unexpectedMarkup : .countsDiffer) {
                try SheetCutter.locate(
                    plan(basis(), input: [], choice, tally), in: MemoryByteSource(sheet(body)), limits: ReadLimits())
            }
        }
    }

    /// Without `r`, but nothing that stays comes after what goes.
    @Test(arguments: [
        ("<row r=\"2\"><c ph=\"1\"/><c/><c/></row>", "<row r=\"2\"><c ph=\"1\"/></row>"),
        (
            "<row r=\"2\"><c/><c r=\"B2\" ph=\"1\"/><c ph=\"1\"/></row>",
            "<row r=\"2\"><c r=\"B2\" ph=\"1\"/><c ph=\"1\"/></row>"
        ),
        ("<row ht=\"5\"/><row><c/></row><row><c/><c/></row>", "<row ht=\"5\"/>"),
        ("<row><c/></row><row r=\"3\" ht=\"5\"/><row ht=\"5\"/>", "<row r=\"3\" ht=\"5\"/><row ht=\"5\"/>"),
    ])
    func whatDoesNotMoveIsCut(rows: String, expected: String) throws {
        let frame = "<sheetFormatPr defaultRowHeight=\"15\"/><sheetData>\(firstRow)"
        for choice in [Choice.cells, .both] {
            #expect(try cut("\(frame)\(rows)</sheetData>", choice) == "\(frame)\(expected)</sheetData>")
        }
    }

    @Test func otherPartsAreRefused() {
        let chart = Array("<chartsheet xmlns=\"\(mainNamespace)\"/>".utf8)
        #expect(throws: SheetCutError.unexpectedMarkup) { try count(chart, basis(row: 0, column: 0)) }
        let latin = Array("<?xml version=\"1.0\" encoding=\"ISO-8859-1\"?><worksheet xmlns=\"\(mainNamespace)\"/>".utf8)
        #expect(throws: SheetCutError.splice(.unsupportedEncoding)) { try count(latin, basis(row: 0, column: 0)) }
        #expect(throws: SheetCutError.self) { try count(sheet(Self.body).dropLast(20), basis()) }
    }

    /// The lexer is broken on purpose: whatever is wrong with the offsets, nothing is cut.
    @Test func aLexerThatDisagreesIsRefused() throws {
        let bytes = sheet(Self.body)
        func attempt(_ tamper: @escaping (inout [XMLTagSpan]) -> Void) throws(SpliceError) {
            let pass = SheetCutPass(basis: basis(), input: [], cutsCells: true)
            _ = try XMLTagWalk.run(
                pass, over: MemoryByteSource(bytes), vocabulary: pass.vocabulary, tracked: SheetCutPass.tracked,
                detailed: SheetCutPass.detailed, limits: ReadLimits(), windowLimit: 1 << 20, tamper: tamper)
        }
        try attempt { _ in }
        #expect(throws: SpliceError.desync) { try attempt { if $0.count > 5 { $0.remove(at: 5) } } }
        #expect(throws: SpliceError.desync) { try attempt { if $0.count > 5 { $0.swapAt(2, 5) } } }
    }

    /// The second pass checks the edges of every patch: another sheet in its place does not go through.
    @Test func patchesOfAnotherSheetAreRefused() throws {
        let bytes = sheet(Self.body)
        let tally = try count(bytes, basis())
        let found = try SheetCutter.locate(
            plan(basis(), input: [], .cells, tally), in: MemoryByteSource(bytes), limits: ReadLimits())
        let other = PatchedSource(MemoryByteSource(sheet(" " + Self.body)), patches: found.patches)
        #expect(throws: PartReadError.self) { try drain(other) { _ in } }
        #expect(other.spliceFailure == .desync)
    }
}

// MARK: - speed

/// Release only: XLOPT_BENCH_FILE, XLOPT_BENCH_PART, XLOPT_BENCH_RUNS (3). All styles look alike, so the whole tail goes.
@Suite struct SheetCutterBenchmark {
    private static let environment = ProcessInfo.processInfo.environment

    @Test(.enabled(if: environment["XLOPT_BENCH_FILE"] != nil && environment["XLOPT_BENCH_PART"] != nil))
    func speed() throws {
        let url = URL(filePath: try #require(Self.environment["XLOPT_BENCH_FILE"]))
        let part = PartName(rawValue: try #require(Self.environment["XLOPT_BENCH_PART"]))
        let package = try openPackage(url)
        let probe = BoundaryProbe()
        _ = try XMLReader(vocabulary: BoundaryProbe.vocabulary, limits: ReadLimits()).parse(
            try package.stream(part), handler: probe)
        let basis = SheetBasis(
            boundary: DataBoundary(maxRow: probe.maxRow, maxColumn: probe.maxColumn),
            styleClasses: [UInt32](repeating: 0, count: 70_000), keep: [])
        let runs = Self.environment["XLOPT_BENCH_RUNS"].flatMap(Int.init) ?? 3
        let clock = ContinuousClock()
        func best(_ name: String, _ body: () throws -> String) throws {
            var seconds = Double.infinity
            var processor = Double.infinity  // says more on a machine busy with other work
            var note = ""
            for _ in 0..<runs {
                let start = Foundation.clock()
                seconds = min(seconds, try clock.measure { note = try body() } / .seconds(1))
                processor = min(processor, Double(Foundation.clock() - start) / Double(CLOCKS_PER_SEC))
            }
            let times = [seconds, processor].map { String(format: "%.3f", $0) }
            print("BENCH \(name): \(times[0]) s, processor \(times[1]) s; \(note)")
        }
        try best("the reading alone") {
            let pass = SheetCutPass(basis: nil, input: nil)
            let summary = try XMLTagWalk.run(
                pass, over: try package.stream(part), vocabulary: pass.vocabulary, tracked: SheetCutPass.tracked,
                detailed: SheetCutPass.detailed, limits: ReadLimits())
            return "\(summary.bytesConsumed) bytes"
        }
        var tally = SheetTally()
        try best("count") {
            tally = try SheetCutter.count(basis: basis, input: [], in: try package.stream(part), limits: ReadLimits())
            return
                "cells \(tally.cells), rows \(tally.rowsTogether), \(tally.cellBytes) bytes, kept \(tally.keptCells.total)"
        }
        let edit = plan(basis, input: [], .both, tally)
        try best("locate") {
            let cut = try SheetCutter.locate(edit, in: try package.stream(part), limits: ReadLimits())
            return "\(cut.patches.patches.count) patches, \(cut.patches.sizeChange) bytes"
        }
        try best("locate and apply") {
            let cut = try SheetCutter.locate(edit, in: try package.stream(part), limits: ReadLimits())
            var bytes = 0
            try drain(PatchedSource(try package.stream(part), patches: cut.patches)) { bytes += $0.count }
            return "\(bytes) bytes left"
        }
        #if canImport(Darwin)
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            print("BENCH peak RSS \(usage.ru_maxrss / 1_000_000) MB")
        #endif
    }
}

private final class BoundaryProbe: XMLEventHandler {
    static let vocabulary = XMLVocabulary(
        [XMLName(.spreadsheetML, "c"), XMLName(.spreadsheetML, "v"), XMLName(.spreadsheetML, "f")]
            + [XMLName(.spreadsheetML, "is"), XMLName(nil, "r")])
    private let cell = vocabulary.id(of: XMLName(.spreadsheetML, "c"))
    private let reference = vocabulary.id(of: XMLName(nil, "r"))
    private var current: XMLCellAddress?
    var maxRow = 0
    var maxColumn = 0

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        if element.name == cell {
            current = reference.flatMap { element.cellAddress($0).value }
        } else if element.name != nil, let current {
            maxRow = max(maxRow, current.row)
            maxColumn = max(maxColumn, current.column)
        }
        return .proceed
    }
}

// MARK: - numbers of links (LINK-001)

private func moves(_ pairs: [UInt32: UInt32], _ expected: Int) -> LinkNumbers {
    LinkNumbers(
        moves: pairs.sorted { $0.key < $1.key }.map { LinkMove(old: $0.key, new: $0.value) }, expected: expected)
}

/// The sheet with new numbers, or the error.
private func renumbered(
    _ bytes: [UInt8], _ numbers: LinkNumbers, chunk: Int = 1 << 20
) throws(SheetCutError) -> (bytes: [UInt8], tally: SheetTally) {
    let found = try SheetCutter.locate(
        SheetEdit(numbers: numbers), in: SmallChunks(bytes, size: chunk), limits: ReadLimits())
    let result = try? apply(found, to: MemoryByteSource(bytes))
    #expect(result.map { Int64($0.count - bytes.count) } == found.tally.linkNumberGrowth)
    return (result ?? [], found.tally)
}

/// `Tools/name001_measure.py`: what LINK-001 makes of the sheets of the fixtures, and `renumber_part` over the sheets of
/// every fixture and open book with a number put at the start of each formula.
@Suite struct SheetLinkReferenceTests {
    private struct Case: Decodable {
        let name: String
        let source, result: Data
        let moves: [[UInt32]]
        let expected: Int

        var numbers: LinkNumbers {
            LinkNumbers(moves: moves.map { LinkMove(old: $0[0], new: $0[1]) }, expected: expected)
        }
    }

    private static let script = #"""
        import base64, io, json, pathlib, re, sys, zipfile
        tools = pathlib.Path(sys.argv[1])
        sys.path[:0] = [str(tools), str(tools / "fixtures")]
        import name001_measure as M
        SHEET = re.compile(rb"<(?:[\w.-]+:)?worksheet\b")
        # the number of a linked object never moves
        ATTRS = re.compile(M.F_ATTR.pattern.replace(b"link|", b"", 1), re.I)
        out = []

        def total(data, table):
            n = 0
            for raw in M.F_TEXT.findall(data) + [a or b for a, b in M.F_ATTR.findall(data)]:
                for m in M.TOK.finditer(M.unescape(raw)):
                    q = M.IN_QUOTES.match(m[3] or "")
                    n += int(m[2] or (q and q[1]) or 0) in table
            return n

        def add(name, source, result, table):
            out.append(dict(name=name, source=base64.b64encode(source).decode(), expected=total(source, table),
                            result=base64.b64encode(result).decode(), moves=sorted(table.items())))

        def parts(z):
            for name in z.namelist():
                if not name.lower().endswith(".xml") or z.getinfo(name).file_size > 1 << 20: continue
                data = z.read(name)
                if data[:2] not in (b"\xff\xfe", b"\xfe\xff") and SHEET.search(data): yield name, data

        def put(m):
            k = 1 if m[1] is not None else 2
            a = m.start(k) - m.start()
            if m[0][:a].endswith(b"/>"): return m[0]  # an empty element: what follows is not in it
            return m[0][:a] + b"[2]S!A1+'[12]a &amp; b'!A1+[3]!N+[4]!N+" + m[0][a:]

        for path in sys.argv[3:]:
            label = pathlib.Path(path).name + ":"
            if sys.argv[2] == "plans":
                p = M.plan(path)
                if not p["renumber"]: continue
                with zipfile.ZipFile(path) as z, zipfile.ZipFile(io.BytesIO(M.apply(path, p))) as r:
                    for name, data in parts(z): add(label + name, data, r.read(name), p["renumber"])
                continue
            try:
                with zipfile.ZipFile(path) as z: found = list(parts(z))
            except Exception:
                continue
            table = {2: 1, 3: 12, 12: 2}
            for name, data in found:
                for pattern in (M.F_TEXT, ATTRS): data = pattern.sub(put, data)
                if total(data, table): add(label + name, data, M.renumber_part(data, table), table)
        json.dump(out, sys.stdout)
        """#

    private static func compare(_ mode: String, _ books: [URL], chunks: [Int]) throws -> [Case] {
        let tools = ExecutorReferenceTests.repository.appending(path: "Tools").path
        let (status, output) = ExecutorReferenceTests.python(
            ["python3", "-I", "-W", "ignore", "-c", script, tools, mode] + books.map(\.path), input: Data())
        try #require(status == 0)
        let cases = try JSONDecoder().decode([Case].self, from: output)
        for item in cases {
            for chunk in chunks {
                do {
                    let own = try renumbered([UInt8](item.source), item.numbers, chunk: chunk)
                    #expect(own.bytes == [UInt8](item.result), "\(item.name)")
                    #expect(own.tally.linkNumbers == item.expected, "\(item.name)")
                } catch {
                    Issue.record("\(item.name): \(error)")
                }
            }
        }
        return cases
    }

    @Test(.enabled(if: ExecutorReferenceTests.available)) func fixturesOfTheCard() throws {
        let cases = try Self.compare("plans", try Fixtures.files("LINK-001"), chunks: [7, 1 << 20])
        #expect(cases.count >= 7)
        #expect(cases.reduce(0) { $0 + $1.expected } >= 10)
    }

    @Test(.enabled(if: ExecutorReferenceTests.available)) func everySheetWithFormulas() throws {
        var books: [URL] = []
        for folder in ["NAME-001", "LINK-001", "RANGE-001", "RANGE-003", "A-02"] { books += try Fixtures.files(folder) }
        let open = Fixtures.root.deletingLastPathComponent().appending(path: "Corpus/public")
        let found = FileManager.default.enumerator(at: open, includingPropertiesForKeys: nil)
        while let url = found?.nextObject() as? URL { books.append(url) }
        // they hold a number where it cannot change
        let refused = ["neg_ole_link_moves.xlsx", "neg_unknown_and_known.xlsx", "neg_unknown_place.xlsx"]
        books.removeAll {
            !["xlsx", "xlsm"].contains($0.pathExtension) || refused.contains($0.lastPathComponent)
        }
        let cases = try Self.compare("forced", books, chunks: [1 << 20])
        #expect(cases.count >= 60)
        #expect(cases.contains { String(decoding: $0.source, as: UTF8.self).contains("<xm:f>[2]S") })
    }
}

@Suite struct SheetLinkNumberTests {
    private func error(_ bytes: [UInt8], _ numbers: LinkNumbers) -> SheetCutError? {
        do throws(SheetCutError) {
            _ = try renumbered(bytes, numbers)
            return nil
        } catch {
            return error
        }
    }

    private let x14 =
        "xmlns:x14=\"http://schemas.microsoft.com/office/spreadsheetml/2009/9/main\" "
        + "xmlns:xm=\"http://schemas.microsoft.com/office/excel/2006/main\""

    /// Cells inside and past the data, a row that begins empty, rules, validation, controls, an extension.
    @Test(arguments: [1, 3, 1 << 20]) func everyPlaceOfASheet(chunk: Int) throws {
        let body =
            "<sheetData><row r=\"1\"><c r=\"A1\"><f>[2]S!A1&amp;\"[2]\"&amp;Tab[2]</f><v>[2]</v></c>"
            + "<c r=\"B1\" t=\"inlineStr\"><is><r><t>[2]</t></r><r><t>[2]</t></r></is></c></row>"
            + "<row r=\"2\"><c r=\"A2\" s=\"1\"/><c r=\"C2\"><f t=\"shared\" ref=\"C2:C3\" si=\"0\">'[2]a &lt; b'!A1</f></c>"
            + "<c r=\"D2\"><f t=\"shared\" si=\"0\"/><v>1</v></c></row></sheetData>"
            + "<conditionalFormatting sqref=\"A1\"><cfRule type=\"expression\" priority=\"1\"><formula>[2]!N</formula></cfRule>"
            + "</conditionalFormatting><dataValidations><dataValidation sqref=\"A1\"><formula1>[2]!L</formula1>"
            + "<formula2>[3]!L</formula2></dataValidation></dataValidations>"
            + "<controls><control><controlPr macro=\"[2]!Run\" linkedCell=\"[2]S!$A$1\" listFillRange='[2]S!$B$1'/>"
            + "</control></controls><extLst><ext \(x14)><x14:conditionalFormattings><x14:conditionalFormatting><x14:cfRule>"
            + "<xm:f>[2]S!$A$1</xm:f></x14:cfRule><xm:sqref>A1</xm:sqref></x14:conditionalFormatting>"
            + "</x14:conditionalFormattings></ext></extLst>"
        let bytes = sheet(body)
        var expected = body
        for text in ["[2]S!A1&", "'[2]a", "[2]!N", "[2]!L", "[2]!Run", "[2]S!$A$1", "[2]S!$B$1"] {
            expected = expected.replacing(text, with: text.replacing("[2]", with: "[10]"))
        }
        let own = try renumbered(bytes, moves([2: 10], 8), chunk: chunk)
        #expect(String(decoding: own.bytes, as: UTF8.self) == String(decoding: sheet(expected), as: UTF8.self))
        #expect(own.tally.linkNumbers == 8 && own.tally.linkNumberGrowth == 8)
        for wrong in [0, 7, 9] { #expect(error(bytes, moves([2: 10], wrong)) == .countsDiffer) }
        #expect(error(bytes, moves([2: 3, 3: 2], 9)) == nil)
    }

    @Test(arguments: [
        "<sheetData/><oleObjects><oleObject link=\"[2]!'!S'\"/></oleObjects>",
        "<sheetData/><headerFooter>[2]</headerFooter>",
        "<sheetData><row r=\"1\"><c r=\"A1\"><f>&#91;2]S!A1</f></c></row></sheetData>",
        "<sheetData><row r=\"1\"><c r=\"A1\"><f><![CDATA[[2]S!A1]]></f></c></row></sheetData>",
        "<sheetData><row r=\"1\"><c r=\"A1\"><f>'C:\\[2]S'!A1</f></c></row></sheetData>",
        "<sheetData><row r=\"1\"><c r=\"A1\"><f>1</f><x>[2]</x></c></row></sheetData>",
        "<sheetData/><conditionalFormatting sqref=\"A1\"><cfRule text=\"[2]\"/></conditionalFormatting>",
        "<sheetData/><z xmlns=\"urn:z\" a=\"[2]\"/>", "<sheetData/>[2]",
    ])
    func aNumberThatCannotMoveIsRefused(body: String) {
        for expected in [0, 1] { #expect(error(sheet(body), moves([2: 1], expected)) == .unexpectedMarkup) }
        #expect(error(sheet(body), moves([3: 1], 0)) == nil)  // it stays
    }

    @Test func contradictoryMovesAreRefused() {
        let wrong: [LinkNumbers] = [
            moves([:], 0), moves([2: 2], 1), moves([0: 1], 0), moves([1: 0], 0), moves([1: 3, 2: 3], 0),
            moves([2: 1], -1),
        ]
        for numbers in wrong { #expect(error(sheet("<sheetData/>"), numbers) == .invalidEdit) }
    }

    /// Refused as the edits of RANGE are, never renumbered in part: whatever the count.
    @Test(arguments: [false, true], [false, true]) func aSheetInUTF16IsRefused(bigEndian: Bool, isDeclared: Bool) {
        let text =
            (isDeclared ? "<?xml version=\"1.0\" encoding=\"UTF-16\"?>" : "")
            + "<worksheet xmlns=\"\(mainNamespace)\"><sheetData><row r=\"1\"><c r=\"A1\"><f>[2]S!A1</f></c></row></sheetData></worksheet>"
        var bytes: [UInt8] = bigEndian ? [0xFE, 0xFF] : [0xFF, 0xFE]
        for unit in text.utf16 {
            let pair = [UInt8(unit >> 8), UInt8(unit & 0xFF)]
            bytes += bigEndian ? pair : pair.reversed()
        }
        for expected in [0, 1] { #expect(error(bytes, moves([2: 1], expected)) == .splice(.unsupportedEncoding)) }
    }

    @Test func aRowWithFormulasLosesItsTail() throws {
        let rows =
            "<row r=\"1\"><c r=\"A1\"><f>[2]S!A1</f><v>1</v></c><c r=\"C1\" s=\"1\"/></row>"
            + "<row r=\"2\"><c r=\"B2\"/><c r=\"C2\"> </c></row>"
        let bytes = sheet(
            "<dimension ref=\"A1:C2\"/><sheetFormatPr defaultRowHeight=\"15\"/><sheetData>\(rows)</sheetData>")
        let own = basis()
        let alone = plan(own, input: [], .cells, try count(bytes, own))
        let both = SheetEdit(basis: alone.basis, cells: alone.cells, numbers: moves([2: 1], 1))
        let found = try SheetCutter.locate(both, in: MemoryByteSource(bytes), limits: ReadLimits())
        #expect(
            String(decoding: try apply(found, to: MemoryByteSource(bytes)), as: UTF8.self)
                == String(
                    decoding: sheet(
                        "<dimension ref=\"A1\"/><sheetFormatPr defaultRowHeight=\"15\"/><sheetData><row r=\"1\"><c r=\"A1\"><f>[1]S!A1</f><v>1</v></c></row></sheetData>"
                    ), as: UTF8.self))
        // the numbers of RANGE-001 are the same with LINK-001 and without
        let without = try SheetCutter.locate(alone, in: MemoryByteSource(bytes), limits: ReadLimits())
        #expect(found.tally.cellBytes == without.tally.cellBytes && found.tally.usedArea == without.tally.usedArea)
    }
}
