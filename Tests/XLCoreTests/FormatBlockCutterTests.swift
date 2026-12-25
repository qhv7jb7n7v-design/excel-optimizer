import Crypto
import Foundation
import Testing

@testable import XLCore
@testable import XLPackage

// RANGE-003 in the byte cutter and the `editSheet` branch of the write (design 3.2, T3).

private let mainNamespace = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
private let relationshipsNamespace = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private func sheet(_ body: String) -> [UInt8] {
    Array(
        #"<worksheet xmlns="\#(mainNamespace)" xmlns:r="\#(relationshipsNamespace)" xmlns:z="urn:z">\#(body)</worksheet>"#
            .utf8)
}

private func drain(_ source: some ByteSource, _ body: (UnsafeRawBufferPointer) -> Void) throws {
    var buffer = [UInt8](repeating: 0, count: 64 << 10)
    while true {
        let count = try buffer.withUnsafeMutableBytes { try source.read(into: $0) }
        if count == 0 { return }
        buffer.withUnsafeBytes { body(UnsafeRawBufferPointer(rebasing: $0[..<count])) }
    }
}

private func locate(_ edit: SheetEdit, _ body: String) throws(SheetCutError) -> SheetCut {
    try SheetCutter.locate(edit, in: MemoryByteSource(sheet(body)), limits: ReadLimits())
}

private func cut(_ body: String, _ edit: SheetEdit) throws -> String {
    let found = try locate(edit, body)
    var result: [UInt8] = []
    try drain(PatchedSource(MemoryByteSource(sheet(body)), patches: found.patches)) { result.append(contentsOf: $0) }
    #expect(Int64(result.count) == Int64(sheet(body).count) + found.patches.sizeChange)
    let empty = String(decoding: sheet(""), as: UTF8.self)
    let head = empty.dropLast("</worksheet>".count).count
    return String(String(decoding: result, as: UTF8.self).dropFirst(head).dropLast("</worksheet>".count))
}

private func edit(_ block: Int, of rules: Int, _ groups: (String, [Int])...) -> SheetEdit {
    SheetEdit(formats: [
        FormatBlockEdit(block: block, rules: rules, groups: groups.map { FormatGroup(sqref: $0.0, rules: $0.1) })
    ])
}

private func failure(_ edit: SheetEdit, _ body: String) -> SheetCutError? {
    do throws(SheetCutError) {
        _ = try locate(edit, body)
        return nil
    } catch {
        return error
    }
}

private func rule(_ priority: Int, _ inside: String = "<formula>1</formula>") -> String {
    #"<cfRule type="expression" priority="\#(priority)">\#(inside)</cfRule>"#
}

private func block(_ areas: String, _ inside: String) -> String {
    #"<conditionalFormatting sqref="\#(areas)">\#(inside)</conditionalFormatting>"#
}

// MARK: - the reference of the techcard

/// One sheet as `Tools/range003_measure.py` decides it: the edits as a plan holds them, and the digest of its result.
private struct ReferenceSheet: Decodable {
    struct Edit: Decodable {
        struct Group: Decodable {
            let sqref: String
            let rules: [Int]
        }
        let block, rules: Int
        let groups: [Group]
    }
    let file, part, sha256: String
    let edits: [Edit]
    let blocks, rules, removed, size: Int64

    var formats: [FormatBlockEdit] {
        edits.map { edit in
            FormatBlockEdit(
                block: edit.block, rules: edit.rules,
                groups: edit.groups.map { FormatGroup(sqref: $0.sqref, rules: $0.rules) })
        }
    }
}

private enum Reference {
    static let repository = Fixtures.root.deletingLastPathComponent().deletingLastPathComponent()

    /// Reads only. The rules of the script are the plan here: the cutter is compared, not the merging.
    static let script = """
        import hashlib, json, sys, zlib
        sys.path.insert(0, sys.argv[1])
        import range003_measure as F
        limit = int(sys.argv[2])
        for path in sys.argv[3:]:
            try:
                pkg = F.P.Package(path)
                if pkg.is_xlsb(): continue
                dxfs, parts = F.dxfs_of(pkg), F.sheet_parts(pkg)
            except (ValueError, KeyError, zlib.error):
                continue
            for name in parts:
                try:
                    if pkg.by_name[name].usize > limit: continue
                    s = F.Sheet(pkg.read(name), dxfs)
                    F.decide(s, F.pivot_priorities(pkg, name))
                except (ValueError, KeyError, zlib.error):
                    continue
                edits = []
                for i, b in enumerate(s.blocks):
                    live = [r for r in b.rules if r.alive]
                    if len(live) == len(b.rules) and not any(r.changed for r in live): continue
                    sets = {}
                    for r in live:
                        text = F.sqref_text(r.rects) if r.changed else None
                        sets.setdefault(text, []).append(b.rules.index(r))
                    edits.append({"block": i, "rules": len(b.rules), "groups": [
                        {"sqref": b.el.attrs["sqref"] if t is None else t, "rules": n} for t, n in sets.items()]})
                out = F.edited_sheet(s)
                print(json.dumps({"file": path, "part": name, "sha256": hashlib.sha256(out).hexdigest(),
                                  "edits": edits, "blocks": len(s.blocks), "rules": len(s.rules),
                                  "removed": sum(not r.alive for r in s.rules), "size": len(out)}), flush=True)
        """

    static func sheets(_ files: [URL], limit: Int = 1 << 40) -> [ReferenceSheet]? {
        let (status, output) = ExecutorReferenceTests.python(
            ["python3", "-I", "-c", script, repository.appending(path: "Tools").path, String(limit)]
                + files.map(\.path), input: Data())
        guard status == 0 else { return nil }
        return try? output.split(separator: UInt8(ascii: "\n")).map {
            try JSONDecoder().decode(ReferenceSheet.self, from: Data($0))
        }
    }

    static let fixtures: [ReferenceSheet]? = {
        guard let files = try? Fixtures.files("RANGE-003") else { return nil }
        return sheets(files.filter { ["xlsx", "xlsm"].contains($0.pathExtension) })
    }()

    /// Empty if the cutter gives the bytes and the numbers of the reference.
    static func differences(_ sheet: ReferenceSheet) throws -> [String] {
        let limits = ReadLimits()
        let file = try ReadOnlyFile(url: URL(filePath: sheet.file))
        let package = ZipPackage(
            file: file, index: try ZipArchiveReader.read(file, limits: limits), limits: limits,
            budget: DecompressionBudget(limit: limits.maxTotalUncompressedBytes))
        let part = PartName(rawValue: "/" + sheet.part)
        let cut = try SheetCutter.locate(
            SheetEdit(formats: sheet.formats), in: try package.stream(part), limits: limits)
        var hash = SHA256()
        var size: Int64 = 0
        try drain(PatchedSource(try package.stream(part), patches: cut.patches)) {
            hash.update(bufferPointer: $0)
            size += Int64($0.count)
        }
        var found: [String] = []
        if hash.finalize().map({ String(format: "%02x", $0) }).joined() != sheet.sha256 { found.append("bytes") }
        if size != sheet.size { found.append("size \(size), reference \(sheet.size)") }
        if !sheet.edits.isEmpty {
            if cut.formats.blocks != sheet.blocks || cut.formats.rules != sheet.rules { found.append("counts") }
            if cut.formats.removedRules != sheet.removed { found.append("removed rules") }
            if cut.formats.sizeChange != cut.patches.sizeChange { found.append("size change") }
        }
        return found
    }
}

/// The cells of a list of ranges, up to row 100: enough to tell the ranges of the fixtures apart.
private func cells(_ sqref: String) -> Set<String> {
    var result: Set<String> = []
    for range in sqref.split(separator: " ") {
        let corners = range.split(separator: ":").map { corner in
            (column: corner.unicodeScalars.first?.value ?? 0, row: Int(corner.dropFirst()) ?? 0)
        }
        guard let first = corners.first, let last = corners.last, first.row <= last.row else { return [] }
        for row in first.row...min(last.row, 100) {
            for column in first.column...last.column { result.insert("\(column) \(row)") }
        }
        if last.row > 100 { result.insert("to \(last.row)") }
    }
    return result
}

@Suite struct FormatBlockReferenceTests {
    @Test(.enabled(if: Reference.fixtures != nil, "python3 is not available"))
    func fixturesGiveTheBytesOfTheReference() throws {
        let sheets = try #require(Reference.fixtures)
        #expect(Set(sheets.map(\.file)).count == 37)  // all but the .xlsb
        #expect(sheets.count { !$0.edits.isEmpty } >= 15)
        #expect(sheets.contains { $0.edits.contains { $0.groups.count > 1 } })
        for sheet in sheets {
            let found = try Reference.differences(sheet)
            #expect(found.isEmpty, "\(URL(filePath: sheet.file).lastPathComponent): \(found)")
        }
    }

    /// The numbers written down in `expected.json`: a mistake common to the code and the script would show.
    @Test(.enabled(if: Reference.fixtures != nil, "python3 is not available"))
    func theReferenceDecidesWhatIsWrittenDown() throws {
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: Fixtures.url("RANGE-003/expected.json")))
        let expected = try #require(json as? [String: [String: Any]])
        var compared = 0
        for sheet in try #require(Reference.fixtures) {
            let name = URL(filePath: sheet.file).lastPathComponent
            let wanted = try #require(expected[name]?["sheet"] as? [String: Any], "\(name)")
            let removed = try #require(wanted["removed"] as? [Any])
            #expect(Int(sheet.removed) == removed.count, "\(name)")
            let ranges = try #require(wanted["sqref"] as? [String: String])
            // the file has the cells in another cut
            let written = Set(sheet.edits.flatMap { $0.groups.map { cells($0.sqref) } })
            #expect(Set(ranges.values.map(cells)).isSubset(of: written), "\(name)")
            compared += 1
        }
        #expect(compared == 37)
    }

    /// Real workbooks: XLOPT_FORMAT_BOOKS is a file with one path per line. Prints numbers only.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["XLOPT_FORMAT_BOOKS"] != nil))
    func realBooksGiveTheBytesOfTheReference() async throws {
        let list = try #require(ProcessInfo.processInfo.environment["XLOPT_FORMAT_BOOKS"])
        let files = try String(contentsOfFile: list, encoding: .utf8).split(separator: "\n").map {
            URL(filePath: String($0))
        }
        let results = await withTaskGroup(of: (Int, Int, Int64, [String]).self) { group in
            var next = files.makeIterator()
            func start(_ file: URL) {
                group.addTask {
                    let name = file.lastPathComponent
                    guard let sheets = Reference.sheets([file], limit: 60 << 20) else {
                        return (0, 0, 0, ["\(name): python"])
                    }
                    var problems: [String] = []
                    for (index, sheet) in sheets.enumerated() {
                        do {
                            let found = try Reference.differences(sheet)
                            if !found.isEmpty { problems.append("\(name) #\(index): \(found)") }
                        } catch {
                            problems.append("\(name) #\(index) edits \(sheet.edits.count) refused: \(error)")
                        }
                    }
                    return (
                        sheets.count, sheets.count { !$0.edits.isEmpty }, sheets.reduce(0) { $0 + $1.removed }, problems
                    )
                }
            }
            for _ in 0..<4 { if let file = next.next() { start(file) } }
            var all: [(Int, Int, Int64, [String])] = []
            for await part in group {
                all.append(part)
                if let file = next.next() { start(file) }
            }
            return all
        }
        let sheets = results.reduce(0) { $0 + $1.0 }
        let edited = results.reduce(0) { $0 + $1.1 }
        print(
            "BOOKS \(files.count), sheets \(sheets), edited \(edited), rules removed \(results.reduce(0) { $0 + $1.2 })"
        )
        for problem in results.flatMap(\.3) { print("BOOKS", problem) }
        #expect(sheets > 0)
    }
}

// MARK: - the rules

@Suite struct FormatBlockCutterTests {
    @Test func aRuleGoesAndTheRangeGrowsInPlace() throws {
        let body = "<sheetData/>\n" + block("A1", " " + rule(1) + "<!-- a --> " + rule(2)) + block("B1", rule(3))
        #expect(
            try cut(body, edit(0, of: 2, ("A1:A3 C1", [0])))
                == "<sheetData/>\n" + block("A1:A3 C1", " " + rule(1) + "<!-- a --> ") + block("B1", rule(3)))
        #expect(
            try cut(body, edit(1, of: 1)) == "<sheetData/>\n" + block("A1", " " + rule(1) + "<!-- a --> " + rule(2)))
        let tally = try locate(edit(1, of: 1), body).formats
        #expect(tally.blocks == 2 && tally.rules == 3 && tally.removedBlocks == 1 && tally.removedRules == 1)
        #expect(tally.cutBytes == Int64(block("B1", rule(3)).utf8.count) && tally.sizeChange == -tally.cutBytes)
    }

    @Test func aSplitRepeatsTheTagWithItsAttributes() throws {
        let tag = #"<conditionalFormatting z:id='7' sqref = 'A1' xmlns:y="urn:y">"#
        let end = "</conditionalFormatting >"
        let body = tag + rule(1) + "\n" + rule(2) + rule(3) + rule(4) + end + "<z:other/>"
        let grown = tag.replacingOccurrences(of: "'A1'", with: "'A1:A9'")
        #expect(
            try cut(body, edit(0, of: 4, ("A1:A9", [0, 3]), ("A1", [1])))
                == grown + rule(1) + rule(4) + end + tag + rule(2) + end + "<z:other/>")
        let tally = try locate(edit(0, of: 4, ("A1:A9", [0, 3]), ("A1", [1])), body).formats
        #expect(tally.splitBlocks == 1 && tally.removedRules == 1)
        #expect(tally.cutBytes == Int64(rule(3).utf8.count))
    }

    /// An unchanged range keeps its bytes, however they are written.
    @Test func theSameRangeIsNotWrittenAgain() throws {
        let body = block("A1&#32;B1", rule(1) + rule(2))
        #expect(try cut(body, edit(0, of: 2, ("A1 B1", [0]))) == block("A1&#32;B1", rule(1)))
        #expect(try locate(edit(0, of: 2, ("A1 B1", [0, 1])), body).patches.patches.isEmpty)
    }

    /// `xml:` is no foreign prefix: a rule goes with it, and one that stays keeps it as written.
    @Test func attributesOfXMLItself() throws {
        let spaced = [1, 2].map { rule($0, "<formula xml:space = 'preserve'> A1>\($0)</formula>") }
        let body = block("A1", spaced[0] + spaced[1])
        #expect(try cut(body, edit(0, of: 2, ("A1:A2", [0]))) == block("A1:A2", spaced[0]))
        #expect(
            try cut(body, edit(0, of: 2, ("A1", [1]), ("A2", [0]))) == block("A1", spaced[1]) + block("A2", spaced[0]))
        #expect(try cut(body, edit(0, of: 2)).isEmpty)
        // only that very prefix
        let near = rule(2, #"<formula z:space="preserve">1</formula>"#)
        #expect(failure(edit(0, of: 2, ("A1", [0])), block("A1", rule(1) + near)) == .unexpectedMarkup)
    }

    /// Extensions and other namespaces that stay in their place are whole; nothing takes them away or repeats them.
    @Test func whatIsUnknownIsKeptOrTheEditIsRefused() throws {
        let extended = rule(1, #"<formula>1</formula><extLst><ext uri="{1}"><z:id>&amp;</z:id></ext></extLst>"#)
        let foreign = #"<z:note a="1"/><extLst><ext uri="{2}"/></extLst>"#
        let body = block("A1", extended + rule(2) + foreign)
        #expect(try cut(body, edit(0, of: 2, ("A1:A2", [0]))) == block("A1:A2", extended + foreign))
        // split and removal of the element
        #expect(failure(edit(0, of: 2, ("A1:A2", [0]), ("A1", [1])), body) == .unexpectedMarkup)
        #expect(failure(edit(0, of: 2), body) == .unexpectedMarkup)
        // the removed rule itself
        #expect(failure(edit(0, of: 2, ("A1", [1])), body) == .unexpectedMarkup)
        let marked = #"<cfRule type="expression" priority="1" z:id="1"/>"#
        #expect(failure(edit(0, of: 2, ("A1", [1])), block("A1", marked + rule(2))) == .unexpectedMarkup)
        #expect(failure(edit(0, of: 1), block("A1", rule(1, "<z:x/>"))) == .unexpectedMarkup)
        // a comment, an instruction or text between the rules
        for between in ["<!--a-->", "<?a b?>", "text"] {
            let body = block("A1", rule(1) + between + rule(2))
            #expect(failure(edit(0, of: 2), body) == .unexpectedMarkup)
            #expect(failure(edit(0, of: 2, ("A1:A2", [0]), ("A1", [1])), body) == .unexpectedMarkup)
        }
        // a split may carry a rule with an extension: it is moved whole, once
        #expect(
            try cut(block("A1", extended + rule(2)), edit(0, of: 2, ("A1", [0]), ("A1:A2", [1])))
                == block("A1", extended) + block("A1:A2", rule(2)))
    }

    @Test func otherCountsAreRefused() {
        let body = block("A1", rule(1) + rule(2))
        #expect(failure(edit(0, of: 1, ("A1", [0])), body) == .countsDiffer)
        #expect(failure(edit(0, of: 3, ("A1", [0])), body) == .countsDiffer)
        #expect(failure(edit(0, of: 3), body) == .countsDiffer)
        #expect(failure(edit(1, of: 2), body) == .invalidEdit)
    }

    private static func wrong(_ rules: Int, _ groups: [(String, [Int])]) -> FormatBlockEdit {
        FormatBlockEdit(block: 0, rules: rules, groups: groups.map { FormatGroup(sqref: $0.0, rules: $0.1) })
    }

    private static let contradictions: [FormatBlockEdit] = [
        FormatBlockEdit(block: -1, rules: 1, groups: []), wrong(0, []), wrong(2, [("A1", [2])]),
        wrong(2, [("A1", [1, 0])]), wrong(2, [("A1", [])]), wrong(2, [("A1", [0]), ("B1", [0])]),
        wrong(2, [("", [0])]), wrong(2, [("A1\"", [0])]), wrong(2, [("A1 ", [0])]),
    ]

    @Test(arguments: contradictions)
    func anEditThatContradictsItselfIsRefused(_ wrong: FormatBlockEdit) {
        #expect(failure(SheetEdit(formats: [wrong]), block("A1", rule(1) + rule(2))) == .invalidEdit)
    }

    @Test func twoEditsOfOneElementAreRefused() {
        let one = FormatBlockEdit(block: 0, rules: 1, groups: [])
        #expect(failure(SheetEdit(formats: [one, one]), block("A1", rule(1))) == .invalidEdit)
    }

    private static let strangePlaces: [String] = {
        let one = rule(1)
        let own = block("A1", one)
        return [
            "<z:a>\(own)</z:a>", "<z:a>\(one)</z:a>", block("A1", "<z:a>\(one)</z:a>"), block("A1", own),
            "<conditionalFormatting>\(one)</conditionalFormatting>",
        ]
    }()

    @Test(arguments: strangePlaces)
    func rulesInAnUnexpectedPlaceAreRefused(_ body: String) {
        #expect(failure(edit(0, of: 1), body + block("A1", rule(1))) == .unexpectedMarkup)
    }

    @Test func limits() throws {
        func run(_ body: String, _ change: SheetEdit, rules: Int64, bytes: Int64) throws -> SheetCutError? {
            let names = FormatBlockCutter.names
            let vocabulary = XMLVocabulary(names)
            let cutter = try #require(
                FormatBlockCutter(change.formats, vocabulary: vocabulary, maxRules: rules, maxBytes: bytes))
            let handler = Alone(cutter)
            _ = try XMLTagWalk.run(
                handler, over: MemoryByteSource(sheet(body)), vocabulary: vocabulary,
                tracked: [FormatBlockCutter.block, FormatBlockCutter.rule], detailed: [FormatBlockCutter.block],
                limits: ReadLimits())
            return handler.failure
        }
        let body = block("A1", rule(1) + rule(2))
        let split = edit(0, of: 2, ("A1", [0]), ("A2", [1]))
        #expect(try run(body, split, rules: 2, bytes: 1_000) == nil)
        #expect(try run(body, split, rules: 1, bytes: 1_000) == .tooManyRules)
        #expect(try run(body, split, rules: 2, bytes: Int64(rule(1).utf8.count)) == .tooManyRules)
        // the rules fit, the elements built of them do not
        #expect(try run(body, split, rules: 2, bytes: Int64(2 * rule(1).utf8.count)) == .tooManyRules)
    }

    private final class Alone: XMLTagHandler {
        let cutter: FormatBlockCutter
        var failure: SheetCutError?
        init(_ cutter: FormatBlockCutter) { self.cutter = cutter }
        func start(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) -> XMLDirective {
            failure = cutter.start(element, tag, window)
            return failure == nil ? .proceed : .stop
        }
        func end(_ name: XMLNameID?, _ element: XMLElementSpan, _ window: XMLTagWindow) -> XMLDirective {
            failure = cutter.end(element, window)
            return failure == nil ? .proceed : .stop
        }
    }

    /// The result does not depend on where the chunks of the source end.
    @Test func chunksDoNotMatter() throws {
        let body = block("A1", rule(1) + "\n" + rule(2) + rule(3)) + block("B1", rule(4))
        let edit = SheetEdit(formats: [
            FormatBlockEdit(
                block: 0, rules: 3,
                groups: [FormatGroup(sqref: "A1:A2", rules: [0]), FormatGroup(sqref: "A1", rules: [2])]),
            FormatBlockEdit(block: 1, rules: 1, groups: []),
        ])
        let whole = try locate(edit, body)
        for size in [1, 2, 7, 61] {
            let source = SmallReads(MemoryByteSource(sheet(body)), size: size)
            #expect(
                try SheetCutter.locate(edit, in: source, limits: ReadLimits()).patches.patches == whole.patches.patches)
        }
    }

    private final class SmallReads: ByteSource {
        let source: MemoryByteSource
        let size: Int
        init(_ source: MemoryByteSource, size: Int) {
            self.source = source
            self.size = size
        }
        func read(into buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
            try source.read(into: UnsafeMutableRawBufferPointer(rebasing: buffer[..<min(size, buffer.count)]))
        }
    }
}

/// LINK-001 with RANGE-003 (design 4.2, 5.2): the rules of a split element are copied, and their numbers change in
/// the copy.
@Suite struct FormatBlockLinkTests {
    private func numbers(_ pairs: [UInt32: UInt32], _ expected: Int) -> LinkNumbers {
        LinkNumbers(
            moves: pairs.sorted { $0.key < $1.key }.map { LinkMove(old: $0.key, new: $0.value) }, expected: expected)
    }

    private func with(_ numbers: LinkNumbers, _ edit: SheetEdit) -> SheetEdit {
        SheetEdit(
            elements: edit.elements, basis: edit.basis, cells: edit.cells, lines: edit.lines, formats: edit.formats,
            numbers: numbers)
    }

    private func linked(_ priority: Int, _ formula: String) -> String {
        rule(priority, "<formula>\(formula)</formula>")
    }

    @Test func theCopiedRulesGetTheNewNumbers() throws {
        let body =
            block("A1:B9", linked(1, "[2]S!A1+[3]!N") + " " + linked(2, "[2]!M") + linked(3, "[2]S!A3&amp;\"[2]\""))
            + block("D1", linked(4, "[3]S!A1"))
        let split = edit(0, of: 3, ("A1:A9", [0, 2]), ("B1:B9", [1]))
        let own = try cut(body, with(numbers([2: 10, 3: 2], 5), split))
        #expect(
            own == block("A1:A9", linked(1, "[10]S!A1+[2]!N") + linked(3, "[10]S!A3&amp;\"[2]\""))
                + block("B1:B9", linked(2, "[10]!M")) + block("D1", linked(4, "[2]S!A1")))
        // the digits are LINK-001's
        let both = try locate(with(numbers([2: 10, 3: 2], 5), split), body)
        #expect(both.formats == (try locate(split, body)).formats)
        #expect(both.tally.linkNumbers == 5 && both.tally.linkNumberGrowth == 3)
        #expect(both.patches.sizeChange == both.formats.sizeChange + 3)
    }

    /// The source is counted: a rule that goes has its numbers in `expected`.
    @Test func removedRulesAreCounted() throws {
        let body = block("A1", linked(1, "[2]!N")) + block("A2", linked(2, "[2]!N") + linked(3, "[2]!M"))
        let moved = numbers([2: 1], 3)
        // a rule cut in place, a whole element, a rule left out of a split
        #expect(
            try cut(body, with(moved, edit(1, of: 2, ("A2", [1]))))
                == block("A1", linked(1, "[1]!N")) + block("A2", linked(3, "[1]!M")))
        #expect(try cut(body, with(moved, edit(1, of: 2))) == block("A1", linked(1, "[1]!N")))
        let three = block("A1", linked(1, "[2]!N") + linked(2, "[2]!O") + linked(3, "[2]!M"))
        #expect(
            try cut(three, with(moved, edit(0, of: 3, ("A1", [0]), ("A2", [2]))))
                == block("A1", linked(1, "[1]!N")) + block("A2", linked(3, "[1]!M")))
        for wrong in [1, 2, 4] {
            #expect(failure(with(numbers([2: 1], wrong), edit(1, of: 2)), body) == .countsDiffer)
        }
        // one that cannot change goes with its rule, and stops the edit in one that stays
        let odd = block("A1", linked(1, "&#91;2]!N") + linked(2, "1"))
        #expect(try cut(odd, with(numbers([2: 1], 1), edit(0, of: 2, ("A1", [1])))) == block("A1", linked(2, "1")))
        #expect(failure(with(numbers([2: 1], 1), edit(0, of: 2, ("A1", [0]))), odd) == .unexpectedMarkup)
        #expect(failure(with(numbers([2: 1], 1), edit(0, of: 2, ("A1", [0]), ("A2", [1]))), odd) == .unexpectedMarkup)
    }

    /// Two passes in either order give the bytes of the one.
    @Test(.enabled(if: Reference.fixtures != nil, "python3 is not available"))
    func theFixturesWithANumberInEveryRule() throws {
        var splits = 0
        for item in try #require(Reference.fixtures) where !item.edits.isEmpty {
            let file = try ReadOnlyFile(url: URL(filePath: item.file))
            let limits = ReadLimits()
            let package = ZipPackage(
                file: file, index: try ZipArchiveReader.read(file, limits: limits), limits: limits,
                budget: DecompressionBudget(limit: limits.maxTotalUncompressedBytes))
            var source: [UInt8] = []
            try drain(try package.stream(PartName(rawValue: "/" + item.part))) { source.append(contentsOf: $0) }
            let text = String(decoding: source, as: UTF8.self)
            let count = text.ranges(of: "<formula>").count
            source = Array(text.replacing("<formula>", with: "<formula>[2]S!A1+[13]!N+").utf8)
            let moved = numbers([2: 13, 13: 2], 2 * count)
            func run(_ edit: SheetEdit, _ bytes: [UInt8]) throws -> [UInt8] {
                let found = try SheetCutter.locate(edit, in: MemoryByteSource(bytes), limits: limits)
                var result: [UInt8] = []
                try drain(PatchedSource(MemoryByteSource(bytes), patches: found.patches)) {
                    result.append(contentsOf: $0)
                }
                return result
            }
            let formats = SheetEdit(formats: item.formats)
            let name = URL(filePath: item.file).lastPathComponent
            let own = try run(with(moved, formats), source)
            guard count > 0 else { continue }
            #expect(own == (try run(formats, try run(SheetEdit(numbers: moved), source))), "\(name)")
            splits += item.edits.count { $0.groups.count > 1 }
        }
        #expect(splits > 0)
    }

    /// LINK-001, RANGE-001 and RANGE-003 on one sheet, with an `x14` rule.
    @Test func withRANGE001OnOneSheet() throws {
        let x14 =
            #"xmlns:x14="http://schemas.microsoft.com/office/spreadsheetml/2009/9/main" "#
            + #"xmlns:xm="http://schemas.microsoft.com/office/excel/2006/main""#
        func extra(_ number: Int) -> String {
            #"<extLst><ext \#(x14)><x14:cfRule><xm:f>[\#(number)]S!$A$1</xm:f></x14:cfRule></ext></extLst>"#
        }
        let body =
            #"<dimension ref="A1:C9"/><sheetFormatPr defaultRowHeight="15"/><sheetData><row r="1"><c r="A1"><f>[2]S!A1</f></c><c r="C1" s="1"/></row>"#
            + #"<row r="9"><c r="B9"/></row></sheetData>"# + block("A1:B1", linked(1, "[2]!N") + linked(2, "[3]!N"))
            + block("A2", linked(3, "[2]!N")) + extra(2)
        let basis = SheetBasis(boundary: DataBoundary(maxRow: 1, maxColumn: 1), styleClasses: [0, 0], keep: [])
        let tally = try SheetCutter.count(
            basis: basis, input: nil, in: MemoryByteSource(sheet(body)), limits: ReadLimits())
        let edit = SheetEdit(
            basis: basis, cells: CellTrim(expected: tally.cellCounts),
            formats: [
                FormatBlockEdit(
                    block: 0, rules: 2,
                    groups: [FormatGroup(sqref: "A1:B2", rules: [0]), FormatGroup(sqref: "A1:B1", rules: [1])]),
                FormatBlockEdit(block: 1, rules: 1, groups: []),
            ], numbers: numbers([2: 1, 3: 12], 5))
        #expect(
            try cut(body, edit)
                == #"<dimension ref="A1"/><sheetFormatPr defaultRowHeight="15"/><sheetData><row r="1"><c r="A1"><f>[1]S!A1</f></c></row></sheetData>"#
                + block("A1:B2", linked(1, "[1]!N")) + block("A1:B1", linked(2, "[12]!N")) + extra(1))
    }
}

// MARK: - the write

/// All three operations and META-001 on one sheet, through the planner, the dry run and the Executor.
@Suite struct SheetEditWriteTests {
    private static let part = PartName(rawValue: "/xl/worksheets/sheet1.xml")

    private static let body =
        #"<dimension ref="A1:C9"/><sheetFormatPr defaultRowHeight="15"/><cols><col min="1" max="1" width="9" style="1"/>"#
        + #"<col min="3" max="3" width="9" style="1"/>"#
        + #"</cols><sheetData><row r="1"><c r="A1"><v>1</v></c><c r="C1" s="1"/></row>"#
        + #"<row r="8" s="1" customFormat="1"/><row r="9"><c r="B9"/></row></sheetData>"#
        + block("A1", rule(1)) + block("A2", rule(2)) + #"<pageSetup orientation="landscape" r:id="rId1"/>"#
        + #"<extLst><ext uri="{0}"><z:a>1</z:a></ext></extLst>"#

    private static let result =
        #"<dimension ref="A1"/><sheetFormatPr defaultRowHeight="15"/><cols><col min="1" max="1" width="9" style="1"/>"#
        + #"<col min="3" max="3" width="9"/></cols>"#
        + #"<sheetData><row r="1"><c r="A1"><v>1</v></c></row></sheetData>"#
        + block("A1:A2", rule(1)) + #"<pageSetup orientation="landscape"/>"#
        + #"<extLst><ext uri="{0}"><z:a>1</z:a></ext></extLst>"#

    private static let basis = SheetBasis(
        boundary: DataBoundary(maxRow: 1, maxColumn: 1), styleClasses: [0, 0], keep: [])

    private static let formats = [
        FormatBlockEdit(block: 0, rules: 1, groups: [FormatGroup(sqref: "A1:A2", rules: [0])]),
        FormatBlockEdit(block: 1, rules: 1, groups: []),
    ]

    private static func edits(formats: [FormatBlockEdit] = formats) throws -> [(String, PartAction)] {
        let tally = try SheetCutter.count(
            basis: basis, input: [], in: MemoryByteSource(sheet(body)), limits: ReadLimits())
        let page = XMLEdit(
            selector: .pageSetup(relationshipIds: ["rId1"]), removal: .attribute(XMLName(.officeRelationships, "id")),
            expectedMatches: 1)
        return [
            ("RANGE-001", .editSheet(SheetEdit(basis: basis, cells: CellTrim(expected: tally.cellCounts)))),
            (
                "RANGE-002",
                .editSheet(SheetEdit(basis: basis, lines: LineStyleTrim(input: [], expected: tally.lineCounts)))
            ),
            ("RANGE-003", .editSheet(SheetEdit(formats: formats))), ("META-001", .edit([page])),
            ("PKG-001", .recompressIfSmaller),
        ]
    }

    private final class Space {
        let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-sheet-\(UUID().uuidString)")
        let source: URL
        init(_ sheet: [UInt8]) throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            source = folder.appending(path: "source.xlsx")
            let office = "http://schemas.openxmlformats.org/"
            let types = office + "package/2006/content-types"
            let main = "application/vnd.openxmlformats-officedocument.spreadsheetml."
            let relationships = #"<Relationships xmlns="\#(office)package/2006/relationships">"#
            func one(_ type: String, _ target: String) -> String {
                relationships
                    + #"<Relationship Id="rId1" Type="\#(relationshipsNamespace)/\#(type)" Target="\#(target)"/></Relationships>"#
            }
            let parts: [(String, [UInt8])] = [
                (
                    "[Content_Types].xml",
                    Array(
                        (#"<Types xmlns="\#(types)"><Default Extension="rels" "#
                            + #"ContentType="application/vnd.openxmlformats-package.relationships+xml"/>"#
                            + #"<Override PartName="/xl/workbook.xml" ContentType="\#(main)sheet.main+xml"/>"#
                            + #"<Override PartName="/xl/worksheets/sheet1.xml" ContentType="\#(main)worksheet+xml"/>"#
                            + #"<Override PartName="/xl/styles.xml" ContentType="\#(main)styles+xml"/>"#
                            + #"<Default Extension="bin" ContentType="\#(main)printerSettings"/></Types>"#).utf8)
                ),
                ("_rels/.rels", Array(one("officeDocument", "xl/workbook.xml").utf8)),
                (
                    "xl/workbook.xml",
                    Array(
                        (#"<workbook xmlns="\#(mainNamespace)" xmlns:r="\#(relationshipsNamespace)">"#
                            + #"<sheets><sheet name="A" sheetId="1" r:id="rId1"/></sheets></workbook>"#).utf8)
                ),
                (
                    "xl/_rels/workbook.xml.rels",
                    Array(
                        one("worksheet", "worksheets/sheet1.xml").replacing(
                            "</Relationships>",
                            with: #"<Relationship Id="rId2" Type="\#(relationshipsNamespace)/styles" "#
                                + #"Target="styles.xml"/></Relationships>"#
                        ).utf8)
                ),
                ("xl/styles.xml", Array(SheetBook.styles.utf8)),
                (
                    "xl/worksheets/_rels/sheet1.xml.rels",
                    Array(one("printerSettings", "../printerSettings/printerSettings1.bin").utf8)
                ),
                ("xl/printerSettings/printerSettings1.bin", [UInt8](repeating: 7, count: 100)),
                ("xl/worksheets/sheet1.xml", sheet),
            ]
            let list = parts.map { [$0.0, Data($0.1).base64EncodedString()] }
            let script = """
                import base64, json, sys, zipfile
                with zipfile.ZipFile(sys.argv[1], "w", zipfile.ZIP_DEFLATED, compresslevel=1) as z:
                    for name, data in json.load(sys.stdin): z.writestr(name, base64.b64decode(data))
                """
            let made = ExecutorReferenceTests.python(
                ["python3", "-I", "-c", script, source.path], input: try JSONEncoder().encode(list))
            try #require(made.status == 0)
        }
        deinit { try? FileManager.default.removeItem(at: folder) }
        var names: [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
        }
    }

    private static func open(_ url: URL) async throws -> (PreflightResult, ZipPackage) {
        let result = await preflight(url, limits: ReadLimits(), log: SilentLog())
        return (result, try #require(result.package as? ZipPackage))
    }

    private static func content(_ url: URL) async throws -> [UInt8] {
        let (_, package) = try await open(url)
        var bytes: [UInt8] = []
        try drain(try package.stream(part)) { bytes.append(contentsOf: $0) }
        return bytes
    }

    /// What goes with the `r:id` of META-001, or L1 refuses the copy.
    private static let settings = [
        PartChange(part: PartName(rawValue: "/xl/printerSettings/printerSettings1.bin"), action: .delete),
        PartChange(
            part: part.relationshipsPart,
            action: .edit([XMLEdit(selector: .relationship(id: "rId1"), removal: .element, expectedMatches: 1)])),
    ]

    private static func planner(
        _ result: PreflightResult, _ edits: [(String, PartAction)]
    ) throws -> Planner {
        try Planner(
            policy: result.policy,
            opportunities: edits.map { id, action in
                OptimizationOpportunity(
                    id: OpportunityID(rawValue: id), risk: .low,
                    changeSet: ChangeSet([PartChange(part: part, action: action)] + (id == "META-001" ? settings : [])))
            })
    }

    @Test(.enabled(if: ExecutorReferenceTests.available, "python3 is not available"))
    func everyCombinationIsWrittenAsEstimated() async throws {
        let space = try Space(sheet(Self.body))
        let before = try Data(contentsOf: space.source)
        let (result, package) = try await Self.open(space.source)
        try #require(result.policy.writeBlockers.isEmpty)
        let planner = try Self.planner(result, try Self.edits())
        let ids = planner.opportunities.map(\.id)
        let dryRun = try DryRun(source: result, planner: planner)
        for mask in 1..<(1 << ids.count) {
            let selection = Set(ids.indices.filter { mask & (1 << $0) != 0 }.map { ids[$0] })
            let plan = try planner.plan(selection: selection)
            let target = space.folder.appending(path: "result.xlsx")
            let report = try await Executor.execute(
                ExecutionRequest(
                    plan: plan, granted: Set(WriteConfirmation.allCases),
                    destination: .sibling(target, overwrite: true), source: space.source),
                source: result, integrity: nil, progress: NoExecutionProgress())
            let estimate = try await dryRun.estimate(selection: selection)
            #expect(estimate.resultSize == report.resultSize && estimate.parts == report.parts, "\(selection)")
            #expect(estimate.savings == report.savings && estimate.overhead == report.overhead, "\(selection)")
            // one pass over the sheet gives what the edits alone would
            var expected = sheet(Self.body)
            let action = plan.changes.first { $0.part == Self.part }?.action
            if case .editSheet(let edit)? = action {
                #expect(report.parts.first { $0.part == Self.part }?.kind == .edited)
                let cut = try SheetCutter.locate(edit, in: try package.stream(Self.part), limits: ReadLimits())
                expected = []
                try drain(PatchedSource(try package.stream(Self.part), patches: cut.patches)) {
                    expected.append(contentsOf: $0)
                }
                #expect(estimate.parts.first { $0.part == Self.part }?.uncompressedAfter == Int64(expected.count))
            } else if case .edit? = action {
                expected = Array(String(decoding: expected, as: UTF8.self).replacing(#" r:id="rId1""#, with: "").utf8)
            }
            #expect(try await Self.content(target) == expected, "\(selection)")
            if selection.count == ids.count { #expect(expected == sheet(Self.result)) }
        }
        #expect(try Data(contentsOf: space.source) == before)
        #expect(space.names == ["result.xlsx", "source.xlsx"])
    }

    /// The way of the executor; L1 does not take such an edit before T13.
    @Test(.enabled(if: ExecutorReferenceTests.available, "python3 is not available"))
    func newNumbersReachTheCopy() async throws {
        let body = "<sheetData/>" + block("A1", rule(1, "<formula>[2]!N</formula>"))
        let space = try Space(sheet(body))
        let (_, package) = try await Self.open(space.source)
        let writer = ZipWriter(source: package.file, index: package.index)
        let entry = try #require(writer.entry(of: Self.part))
        for (expected, isRefused) in [(1, false), (2, true)] {
            let edit = SheetEdit(numbers: LinkNumbers(moves: [LinkMove(old: 2, new: 1)], expected: expected))
            let change = PlannedChange(part: Self.part, action: .editSheet(edit), contributions: [])
            let transformer = try PartTransformer(
                plan: ExecutionPlan(selected: [], changes: [change], scope: .full, requiredConfirmations: []),
                package: package, xmlLimits: ReadLimits(), writer: writer)
            if isRefused {
                await #expect(throws: ExecutionError.plan(.spliceFailed(part: Self.part, .countsDiffer))) {
                    _ = try await transformer.replacement(entry)
                }
                continue
            }
            guard case .compressed(_, let crc, _) = try await transformer.replacement(entry) else {
                Issue.record("the sheet was streamed")
                return
            }
            #expect(crc == PartChecksum.crc32(sheet(body.replacing("[2]", with: "[1]"))))
            #expect(transformer.sheetCounts[entry]?.tally.linkNumbers == 1)
        }
    }

    @Test(.enabled(if: ExecutorReferenceTests.available, "python3 is not available"))
    func wrongCountsStopTheWriteAndTheEstimate() async throws {
        let space = try Space(sheet(Self.body))
        let (result, _) = try await Self.open(space.source)
        let wrong = [FormatBlockEdit(block: 0, rules: 2, groups: [FormatGroup(sqref: "A1:A2", rules: [0])])]
        let planner = try Self.planner(result, try Self.edits(formats: wrong))
        let selection = Set(planner.opportunities.map(\.id))
        let expected = ExecutionError.plan(.spliceFailed(part: Self.part, .countsDiffer))
        let request = ExecutionRequest(
            plan: try planner.plan(selection: selection), granted: Set(WriteConfirmation.allCases),
            destination: .sibling(space.folder.appending(path: "result.xlsx"), overwrite: false), source: space.source)
        await #expect(throws: expected) {
            _ = try await Executor.execute(
                request, source: result, integrity: nil, progress: NoExecutionProgress())
        }
        await #expect(throws: expected) {
            _ = try await DryRun(source: result, planner: planner).estimate(selection: selection)
        }
        #expect(space.names == ["source.xlsx"])
    }

    @Test(.enabled(if: ExecutorReferenceTests.available, "python3 is not available"))
    func cancellingStopsTheSheetEdit() async throws {
        let rows = (2...60_000).map { #"<row r="\#($0)"><c r="A\#($0)"/></row>"# }.joined()
        let body = #"<sheetData><row r="1"><c r="A1"><v>1</v></c></row>"# + rows + "</sheetData>" + block("A1", rule(1))
        let space = try Space(sheet(body))
        let (result, package) = try await Self.open(space.source)
        let planner = try Self.planner(
            result, [("RANGE-003", .editSheet(SheetEdit(formats: [FormatBlockEdit(block: 0, rules: 1, groups: [])])))])
        let plan = try planner.plan(selection: Set(planner.opportunities.map(\.id)))
        let writer = ZipWriter(source: package.file, index: package.index)
        let entry = try #require(writer.entry(of: Self.part))
        let info = package.index.entries[entry]
        var job = PartJob(
            entry: entry, part: Self.part, edits: nil, sourceSize: info.uncompressedSize, sourceCRC: info.crc32)
        guard case .editSheet(let edit)? = plan.changes.first?.action else { return #expect(Bool(false)) }
        job.sheet = edit
        let fixed = job
        let outcome = await Task { () -> Result<CompressedPart, ExecutionError> in
            withUnsafeCurrentTask { $0?.cancel() }
            return PartCompression.run(fixed, package: package, limits: ReadLimits())
        }.value
        guard case .failure(.cancelled) = outcome else { return #expect(Bool(false), "\(outcome)") }
        // and inside the first pass, not only before it
        let located = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return failure(edit, body)
        }.value
        #expect(located == .splice(.cancelled))
    }
}

/// A sheet edit above the buffer of 256 MiB goes through the streamed codec. Large: only with XLOPT_EXECUTOR_LARGE=1.
@Suite struct SheetEditLargePartTests {
    @Test(.enabled(if: ExecutorLargePartTests.enabled && ExecutorReferenceTests.available, "XLOPT_EXECUTOR_LARGE=1"))
    func aSheetAboveTheBufferIsStreamed() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-sheet-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "large.xlsx")
        let made = ExecutorReferenceTests.python(
            ["python3", "-I", "-c", ExecutorLargePartTests.generator, url.path], input: Data())
        try #require(made.status == 0)
        let source = await preflight(url, limits: ReadLimits(), log: SilentLog())
        let part = PartName(rawValue: "/xl/worksheets/sheet1.xml")
        let page = XMLEdit(
            selector: .pageSetup(relationshipIds: ["rId1"]), removal: .attribute(XMLName(.officeRelationships, "id")),
            expectedMatches: 1)
        // the same cut as an `edit` and as a sheet edit: the same bytes
        let package = try #require(source.package as? ZipPackage)
        let writer = ZipWriter(source: package.file, index: package.index)
        let entry = try #require(writer.entry(of: part))
        var digests: [[UInt8]] = []
        var sizes: [UInt64] = []
        for action in [PartAction.edit([page]), .editSheet(SheetEdit(elements: [page]))] {
            let plan = ExecutionPlan(
                selected: [], changes: [PlannedChange(part: part, action: action, contributions: [])], scope: .full,
                requiredConfirmations: [])
            let transformer = try PartTransformer(
                plan: plan, package: package, xmlLimits: ReadLimits(), writer: writer)
            guard case .stream(let produce) = try await transformer.replacement(entry) else {
                Issue.record("the sheet was buffered")
                return
            }
            let sink = HashingSink()
            sizes.append(try produce(sink).uncompressedSize)
            digests.append(Array(sink.hash.finalize()))
        }
        #expect(digests[0] == digests[1])
        #expect(sizes[0] == sizes[1] && sizes[0] > UInt64(Deflater.bufferLimit))
        let size = package.index.entries[entry].uncompressedSize
        #expect(Int64(sizes[0]) == size - Int64(#" r:id="rId1""#.utf8.count))
    }

    private final class HashingSink: ByteSink {
        var hash = SHA256()
        private(set) var bytesWritten: Int64 = 0
        func write(_ bytes: UnsafeRawBufferPointer) throws {
            hash.update(bufferPointer: bytes)
            bytesWritten += Int64(bytes.count)
        }
    }
}

// MARK: - time and memory

/// XLOPT_FORMAT_BENCH=1, release build: a sheet of about 100 MB made on the fly, with 20 000 changed elements.
@Suite struct FormatBlockBenchmark {
    private static let blocks = 20_000

    /// Rows, then the conditional formatting; nothing of it is kept in memory.
    private final class LargeSheet: ByteSource {
        private var next = 0
        private var pending: [UInt8] = []
        private var offset = 0
        private let chunks = 1_000

        private func refill() {
            offset = 0
            pending.removeAll(keepingCapacity: true)
            var text = ""
            switch next {
            case 0: text = #"<worksheet xmlns="\#(mainNamespace)"><sheetData>"#
            case 1...chunks:
                for row in ((next - 1) * 250 + 1)...(next * 250) {
                    text += #"<row r="\#(row)" spans="1:10">"#
                    for column in ["A", "B", "C", "D", "E", "F", "G", "H", "I", "J"] {
                        text += #"<c r="\#(column)\#(row)" s="12"><v>\#(row &* 7919 % 100_003)</v></c>"#
                    }
                    text += "</row>"
                }
            case chunks + 1:
                text = "</sheetData>"
                for index in 0..<FormatBlockBenchmark.blocks {
                    text += block("A\(index + 1)", rule(2 * index + 1) + rule(2 * index + 2))
                }
                text += "</worksheet>"
            default: return
            }
            next += 1
            pending = Array(text.utf8)
        }

        func read(into buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
            if offset == pending.count { refill() }
            let count = min(buffer.count, pending.count - offset)
            buffer.copyBytes(from: pending[offset..<(offset + count)])
            offset += count
            return count
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["XLOPT_FORMAT_BENCH"] != nil))
    func aLargeSheet() throws {
        // a third each: the element goes, one rule goes and the range grows, the element is split
        let formats = (0..<Self.blocks).map { index -> FormatBlockEdit in
            let grown = "A\(index + 1):C\(index + 1)"
            let groups: [FormatGroup] =
                switch index % 3 {
                case 0: []
                case 1: [FormatGroup(sqref: grown, rules: [0])]
                default: [FormatGroup(sqref: grown, rules: [0]), FormatGroup(sqref: "A\(index + 1)", rules: [1])]
                }
            return FormatBlockEdit(block: index, rules: 2, groups: groups)
        }
        func measure(_ name: String, _ body: () throws -> String) throws {
            var best = Double.infinity
            var note = ""
            for _ in 0..<3 {
                let start = clock()
                note = try body()
                best = min(best, Double(clock() - start) / 1_000_000)  // `CLOCKS_PER_SEC` of POSIX
            }
            print("BENCH \(name): processor \(String(format: "%.3f", best)) s; \(note)")
        }
        try measure("the sheet made") {
            var size = 0
            try drain(LargeSheet()) { size += $0.count }
            return "\(size) bytes"
        }
        try measure("locate without formats") {
            let cut = try SheetCutter.locate(SheetEdit(), in: LargeSheet(), limits: ReadLimits())
            return "\(cut.patches.patches.count) patches"
        }
        try measure("locate") {
            let cut = try SheetCutter.locate(SheetEdit(formats: formats), in: LargeSheet(), limits: ReadLimits())
            return "\(cut.patches.patches.count) patches, \(cut.formats.removedRules) rules removed"
        }
        try measure("locate and apply") {
            let cut = try SheetCutter.locate(SheetEdit(formats: formats), in: LargeSheet(), limits: ReadLimits())
            var size = 0
            try drain(PatchedSource(LargeSheet(), patches: cut.patches)) { size += $0.count }
            return "\(size) bytes left"
        }
        #if canImport(Darwin)
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            print("BENCH peak RSS \(usage.ru_maxrss / 1_000_000) MB")
        #endif
    }
}
