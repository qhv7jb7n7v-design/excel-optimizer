import Foundation
import Testing

@testable import XLCore
@testable import XLPackage

// MARK: - helpers

private let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
private let relationships = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"

private func moves(_ pairs: [UInt32: UInt32], expected: Int) -> LinkNumbers {
    LinkNumbers(
        moves: pairs.sorted { $0.key < $1.key }.map { LinkMove(old: $0.key, new: $0.value) }, expected: expected)
}

private func edit(
    names: IndexedCut? = nil, links: IndexedCut? = nil, numbers: LinkNumbers? = nil, elements: [XMLEdit] = []
) -> FormulaPartEdit {
    FormulaPartEdit(elements: elements, names: names, links: links, numbers: numbers)
}

/// Small reads: every construct meets the edge of a chunk somewhere.
private final class Pieces: ByteSource {
    private let bytes: [UInt8]
    private let size: Int
    private var offset = 0

    init(_ bytes: [UInt8], size: Int) {
        self.bytes = bytes
        self.size = size
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
        let count = min(size, buffer.count, bytes.count - offset)
        for index in 0..<count { buffer[index] = bytes[offset + index] }
        offset += count
        return count
    }
}

private func drain(_ source: some ByteSource) throws -> [UInt8] {
    var result: [UInt8] = []
    var chunk = [UInt8](repeating: 0, count: 65_536)
    while true {
        let count = try chunk.withUnsafeMutableBytes { try source.read(into: $0) }
        if count == 0 { return result }
        result += chunk[..<count]
    }
}

private struct Outcome {
    let bytes: [UInt8]
    let tally: FormulaPartTally

    var text: String { String(decoding: bytes, as: UTF8.self) }
}

private func apply(_ edit: FormulaPartEdit, to bytes: [UInt8], chunk: Int = 1 << 20) throws -> Outcome {
    let cut = try FormulaPartCutter.locate(edit, in: Pieces(bytes, size: chunk), limits: ReadLimits())
    let source = PatchedSource(MemoryByteSource(bytes), patches: cut.patches)
    let result = try drain(source)
    #expect(source.spliceFailure == nil)
    return Outcome(bytes: result, tally: cut.tally)
}

private func apply(_ edit: FormulaPartEdit, to text: String, chunk: Int = 1 << 20) throws -> Outcome {
    try apply(edit, to: Array(text.utf8), chunk: chunk)
}

/// The error, or nil if the edit went through.
private func refusal(_ edit: FormulaPartEdit, _ text: String) -> FormulaPartCutError? {
    do throws(FormulaPartCutError) {
        _ = try FormulaPartCutter.locate(edit, in: MemoryByteSource(Array(text.utf8)), limits: ReadLimits())
        return nil
    } catch {
        return error
    }
}

private func workbook(_ body: String) -> String {
    "<?xml version=\"1.0\"?><workbook xmlns=\"\(main)\" xmlns:r=\"\(relationships)\">\(body)</workbook>"
}

private func table(_ formula: String) -> String {
    "<table xmlns=\"\(main)\"><calculatedColumnFormula>\(formula)</calculatedColumnFormula></table>"
}

private let twoLinks =
    "<externalReferences><externalReference r:id=\"a\"/><externalReference r:id=\"b\"/></externalReferences>"
private let threeNames =
    "<definedNames><definedName name=\"A\">[1]S!$A$1</definedName><definedName name=\"B\">1</definedName>"
    + "<definedName name=\"C\">[2]S!$A$1+[2]T!B2</definedName></definedNames>"

// MARK: - names and links of the workbook

@Suite struct FormulaPartCutterListTests {
    @Test(arguments: [1, 3, 17, 1 << 20])
    func cutsByNumberAndMovesTheRest(chunk: Int) throws {
        let source = workbook("<sheets/>" + twoLinks + threeNames + "<calcPr/>")
        let edit = edit(
            names: IndexedCut(total: 3, indices: [0]), links: IndexedCut(total: 2, indices: [0]),
            numbers: moves([2: 1], expected: 2))
        let result = try apply(edit, to: source, chunk: chunk)
        #expect(
            result.text
                == workbook(
                    "<sheets/><externalReferences><externalReference r:id=\"b\"/></externalReferences><definedNames>"
                        + "<definedName name=\"B\">1</definedName><definedName name=\"C\">[1]S!$A$1+[1]T!B2</definedName>"
                        + "</definedNames><calcPr/>"))
        #expect(result.tally.names == [Int64("<definedName name=\"A\">[1]S!$A$1</definedName>".utf8.count)])
        #expect(result.tally.links == [Int64("<externalReference r:id=\"a\"/>".utf8.count)])
        #expect(result.tally.namesFrame == 0 && result.tally.linksFrame == 0)
        #expect(result.tally.numbers == 2)
    }

    @Test func anEmptiedListGoesWhole() throws {
        let source = workbook(twoLinks + "<definedNames>\n <definedName name=\"A\">1</definedName>\n</definedNames>")
        let edit = edit(names: IndexedCut(total: 1, indices: [0]), links: IndexedCut(total: 2, indices: [0, 1]))
        let result = try apply(edit, to: source)
        #expect(result.text == workbook(""))
        #expect(result.tally.linksFrame == Int64("<externalReferences></externalReferences>".utf8.count))
        #expect(result.tally.namesFrame == Int64("<definedNames>\n \n</definedNames>".utf8.count))
        // the shares add up to what is gone
        let gone = source.utf8.count - result.bytes.count
        let shares = result.tally.names + result.tally.links + [result.tally.namesFrame, result.tally.linksFrame]
        #expect(shares.reduce(0, +) == Int64(gone))
    }

    @Test(arguments: ["<!-- x -->", "<x:y xmlns:x=\"u\"/>", "text"])
    func aListWithSomethingElseIsNotCutWhole(extra: String) {
        for body in [
            "\(extra)<definedName name=\"A\">1</definedName>", "<definedName name=\"A\">1</definedName>\(extra)",
        ] {
            let source = workbook("<definedNames>\(body)</definedNames>")
            #expect(refusal(edit(names: IndexedCut(total: 1, indices: [0])), source) == .unexpectedMarkup)
        }
    }

    @Test func anotherTotalIsRefused() {
        let source = workbook(twoLinks + threeNames)
        for total in [2, 4] {
            #expect(refusal(edit(names: IndexedCut(total: total, indices: [0])), source) == .countsDiffer)
        }
        for total in [1, 3] {
            #expect(refusal(edit(links: IndexedCut(total: total, indices: [0])), source) == .countsDiffer)
        }
    }

    @Test func aNameOutsideItsListIsRefused() {
        let source = workbook("<ext>" + threeNames + "</ext>")
        #expect(refusal(edit(names: IndexedCut(total: 3, indices: [0])), source) == .unexpectedMarkup)
    }

    @Test func numbersOfACutNameAreCountedAndNotJudged() throws {
        let body =
            "<definedNames><definedName name=\"A\">[2]S!A1+&#91;2]S!A1</definedName><definedName name=\"B\">1</definedName></definedNames>"
        let cut = IndexedCut(total: 2, indices: [0])
        // the reference to "[" cannot be edited, and need not be
        let result = try apply(edit(names: cut, numbers: moves([2: 1], expected: 2)), to: workbook(body))
        #expect(result.text == workbook("<definedNames><definedName name=\"B\">1</definedName></definedNames>"))
        #expect(result.tally.numbers == 2)
    }

    /// `expected` counts the source: the number of the cut name too, though only the live one is changed.
    @Test func aCutAndALiveNameWithOneNumber() throws {
        let live = "<definedName name=\"B\">[2]S!$B$1</definedName>"
        let source = workbook(
            "<definedNames><definedName name=\"A\">[2]S!$A$1</definedName>" + live + "</definedNames>")
        let cut = IndexedCut(total: 2, indices: [0])
        let result = try apply(edit(names: cut, numbers: moves([2: 1], expected: 2)), to: source)
        #expect(result.text == workbook("<definedNames>\(live.replacing("[2]", with: "[1]"))</definedNames>"))
        #expect(result.tally.numbers == 2)
        #expect(refusal(edit(names: cut, numbers: moves([2: 1], expected: 1)), source) == .countsDiffer)
    }

    @Test func contradictoryEditsAreRefused() {
        let source = workbook(threeNames)
        let bad = [
            edit(), edit(names: IndexedCut(total: 3, indices: [])), edit(names: IndexedCut(total: 3, indices: [3])),
            edit(names: IndexedCut(total: 3, indices: [1, 1])),
            edit(numbers: LinkNumbers(moves: [], expected: 0)), edit(numbers: moves([2: 2], expected: 2)),
            edit(numbers: moves([0: 1], expected: 0)), edit(numbers: moves([1: 0], expected: 1)),
            edit(numbers: moves([2: 1, 3: 1], expected: 2)),
            edit(numbers: LinkNumbers(moves: [LinkMove(old: 2, new: 1), LinkMove(old: 2, new: 3)], expected: 2)),
            edit(elements: [
                XMLEdit(
                    selector: .relationship(id: "a"), removal: .element, expectedMatches: 1)
            ]),
        ]
        for edit in bad { #expect(refusal(edit, source) == .invalidEdit) }
    }

    @Test func printerSettingsAreCutBesideNumbers() throws {
        let source =
            "<chartsheet xmlns=\"\(main)\" xmlns:r=\"\(relationships)\"><pageSetup orientation=\"portrait\" r:id=\"p\"/>"
            + "<formula>[2]S!A1</formula></chartsheet>"
        let removal = XMLEdit(
            selector: .pageSetup(relationshipIds: ["p"]), removal: .attribute(XMLName(.officeRelationships, "id")),
            expectedMatches: 1)
        let result = try apply(edit(numbers: moves([2: 1], expected: 1), elements: [removal]), to: source)
        #expect(result.text == source.replacing(" r:id=\"p\"", with: "").replacing("[2]", with: "[1]"))
        #expect(result.tally.elements == [Int64(" r:id=\"p\"".utf8.count)])
        #expect(
            refusal(edit(elements: [removal]), source.replacing("r:id=\"p\"", with: "r:id=\"q\""))
                == .splice(.matchCount(edit: 0, expected: 1, found: 0)))
    }
}

// MARK: - numbers

@Suite struct FormulaPartCutterNumberTests {
    @Test func aColumnNamedByANumberIsNoLink() throws {
        let formula = "Таб[2]+[2]S!A1+\"[2]\"+SUM(Таб[[#All],[2]])+'C:\\[2]S'!A1*0"
        let result = try? apply(edit(numbers: moves([2: 1], expected: 1)), to: table("Таб[2]+[2]S!A1+\"[2]\""))
        #expect(result?.text == table("Таб[2]+[1]S!A1+\"[2]\""))
        // a path before the number: the lexer does not call it a link, so nothing moves
        #expect(refusal(edit(numbers: moves([2: 1], expected: 1)), table(formula)) == .numberInUnknownPlace)
    }

    @Test func numbersSwapAtOnceAndGrow() throws {
        let result = try apply(
            edit(numbers: moves([1: 2, 2: 10, 10: 1], expected: 4)),
            to: table("[1]S!A1+[2]S!A1+'[10]a b'!A1+[0]!N+[3]S!A1+[1]!M"))
        #expect(result.text == table("[2]S!A1+[10]S!A1+'[1]a b'!A1+[0]!N+[3]S!A1+[2]!M"))
    }

    @Test func anotherCountIsRefused() {
        for expected in [0, 1, 3] {
            #expect(
                refusal(edit(numbers: moves([2: 1], expected: expected)), table("[2]S!A1+[2]S!A2")) == .countsDiffer)
        }
        #expect(refusal(edit(numbers: moves([2: 1], expected: 2)), table("[2]S!A1+[2]S!A2")) == nil)
    }

    @Test(arguments: [
        "<table xmlns=\"\(main)\"><other>[2]S!A1</other></table>",
        "<table xmlns=\"\(main)\" name=\"[2]S\"/>",
        "<table xmlns=\"\(main)\"><f xmlns=\"urn:x\">[2]S!A1</f></table>",
        "<table xmlns=\"\(main)\"><oleObject link=\"[2]!'!Sheet'\"/></table>",
        "<table xmlns=\"\(main)\"><oleObject link=\"&#x5B;&#50;]!'!Sheet'\"/></table>",
        "<table xmlns=\"\(main)\"><x>a</x>tail <![CDATA[[2]]]></table>",
        "<table xmlns=\"\(main)\"><f><![CDATA[[2]S!A1]]></f></table>",
        "<table xmlns=\"\(main)\"><f>&#91;2]S!A1</f></table>",
        "<table xmlns=\"\(main)\"><f>&#091;2&#x5d;S!A1</f></table>",
        "<table xmlns=\"\(main)\"><f>[<!-- -->2]S!A1</f></table>",
    ])
    func aNumberThatCannotMoveIsNeverSkipped(source: String) {
        for expected in [0, 1] {
            #expect(refusal(edit(numbers: moves([2: 1], expected: expected)), source) == .numberInUnknownPlace)
        }
        // the same number does not matter if it stays
        #expect(refusal(edit(numbers: moves([3: 2], expected: 0)), source) == nil)
    }

    @Test func commentsAndOtherNumbersDoNotMatter() throws {
        let source =
            "<?x [2]?><!-- [2] --><table xmlns=\"\(main)\"><other>[65] [22] [ 2] [2a] []</other><f>[2]S!A1</f></table><!--[2]-->"
        let result = try apply(edit(numbers: moves([2: 1], expected: 1)), to: source)
        #expect(result.text == source.replacing("<f>[2]", with: "<f>[1]"))
    }

    @Test func coloursOfVMLAreNoNumbers() throws {
        let source =
            "<xml xmlns:v=\"urn:schemas-microsoft-com:vml\" xmlns:x=\"urn:schemas-microsoft-com:office:excel\">"
            + "<v:shape fillcolor=\"window [2]\"><x:ClientData><x:FmlaLink>[2]S!$A$1</x:FmlaLink></x:ClientData></v:shape></xml>"
        let result = try apply(edit(numbers: moves([2: 1], expected: 1)), to: source)
        #expect(result.text == source.replacing("[2]S", with: "[1]S"))
        #expect(refusal(edit(numbers: moves([2: 1], expected: 0)), source) == .countsDiffer)
    }

    @Test func extensionNamespacesOfFormulas() throws {
        for uri in [
            "http://schemas.microsoft.com/office/drawing/2012/chart",
            "http://schemas.microsoft.com/office/drawing/2014/chartex",
            "http://schemas.microsoft.com/office/excel/2006/main",
            "http://schemas.openxmlformats.org/drawingml/2006/chart", "http://purl.oclc.org/ooxml/drawingml/chart",
        ] {
            let source = "<z:a xmlns:z=\"\(uri)\"><z:f>[2]S!$A$1</z:f></z:a>"
            #expect(
                try apply(edit(numbers: moves([2: 1], expected: 1)), to: source).text
                    == source.replacing("[2]", with: "[1]"))
        }
    }

    /// The whole table: every place is edited, a closed one refuses.
    @Test func everyPlaceOfTheTable() throws {
        let one = edit(numbers: moves([2: 1], expected: 1))
        func uri(_ name: XMLName) throws -> String {
            try #require(XMLNamespace.known.first { $0.namespace == name.namespace }?.uri)
        }
        for name in FormulaPlaces.texts {
            let source = "<p:\(name.localName) xmlns:p=\"\(try uri(name))\">[2]S!A1</p:\(name.localName)>"
            // names and links of the workbook stand in their lists only
            guard name.localName != "definedName" else { continue }
            #expect(try apply(one, to: source).text == source.replacing("[2]", with: "[1]"), "\(name)")
        }
        for place in FormulaPlaces.attributes {
            let source =
                "<p:\(place.element.localName) xmlns:p=\"\(try uri(place.element))\" \(place.name.localName)=\"[2]S!A1\"/>"
            switch place.access {
            case .edited: #expect(try apply(one, to: source).text == source.replacing("[2]", with: "[1]"), "\(place)")
            case .closed: #expect(refusal(one, source) == .numberInUnknownPlace, "\(place)")
            }
        }
    }

    @Test(arguments: [1, 2, 5]) func everyEdgeOfAChunk(chunk: Int) throws {
        let source =
            "<table xmlns=\"\(main)\"><a b='x&lt;[7]'/><f>1&lt;[12]S!A1</f><controlPr macro=\"&quot;&quot;&amp;[12]!Run\"/></table>"
        let result = try apply(edit(numbers: moves([12: 3], expected: 2)), to: source, chunk: chunk)
        #expect(result.text == source.replacing("[12]", with: "[3]"))
    }

    @Test func aPartInUTF16IsRefused() {
        var bytes: [UInt8] = [0xFF, 0xFE]
        for unit in table("[2]S!A1").utf16 { bytes += [UInt8(unit & 0xFF), UInt8(unit >> 8)] }
        #expect(throws: FormulaPartCutError.self) { try apply(edit(numbers: moves([2: 1], expected: 0)), to: bytes) }
    }
}

// MARK: - a large part

/// `count` formulas after one another, made as they are read.
private final class LargeTable: ByteSource {
    private var left: Int
    private var pending: [UInt8]
    private var offset = 0
    private var ended = false
    private(set) var size: Int64 = 0

    init(_ count: Int) {
        left = count
        pending = Array("<table xmlns=\"\(main)\">".utf8)
    }

    static let row = Array(("<f>[2]S!A1+\"[2]\"</f><f>" + String(repeating: "SUM(A1:B2)*", count: 40) + "1</f>").utf8)

    func read(into buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
        if offset == pending.count {
            offset = 0
            if left > 0 {
                left -= 1
                pending = Self.row
            } else {
                pending = ended ? [] : Array("</table>".utf8)
                ended = true
            }
        }
        let count = min(buffer.count, pending.count - offset)
        for index in 0..<count { buffer[index] = pending[offset + index] }
        offset += count
        size += Int64(count)
        return count
    }
}

@Suite struct FormulaPartCutterLargeTests {
    @Test func aLargePartNeedsOnlyItsPatches() throws {
        let count = 4_000
        let source = LargeTable(count)
        let cut = try FormulaPartCutter.locate(
            edit(numbers: moves([2: 10], expected: count)), in: source, limits: ReadLimits())
        #expect(source.size > 1_800_000)
        #expect(cut.tally.numbers == count)
        #expect(cut.patches.sizeChange == Int64(count))
        #expect(throws: FormulaPartCutError.tooManyPatches) {
            try FormulaPartCutter.locate(
                edit(numbers: moves([2: 10], expected: count)), in: LargeTable(count), limits: ReadLimits(),
                patchLimit: 100)
        }
    }

    /// What waits in the scanner does not grow with the part.
    @Test func theScannerForgetsWhatWasJudged() {
        let scanner = NumberScanner([2])
        let bytes = Array("<f>[2]</f>".utf8)
        for index in 0..<10_000 {
            bytes.withUnsafeBytes { scanner.feed($0) }
            #expect(scanner.discard(upTo: Int64((index + 1) * bytes.count)))
            if scanner.waiting != 0 {
                Issue.record("it keeps judged numbers")
                return
            }
        }
    }
}

// MARK: - the same bytes as the reference of the techcards

/// `Tools/name001_measure.py` plans and edits the fixtures of NAME-001 and LINK-001. Then its `renumber_part` runs
/// over every part with formulas that is no sheet, of the fixtures and of the open books: a number is put at the
/// start of every formula first, since real parts seldom hold one.
@Suite struct FormulaPartReferenceTests {
    private struct Case: Decodable {
        struct Cut: Decodable {
            let total: Int
            let indices: [UInt32]
        }
        let name: String
        let source: Data
        let result: Data
        let names: Cut?
        let links: Cut?
        let moves: [[UInt32]]
        let expected: Int

        var edit: FormulaPartEdit {
            func cut(_ cut: Cut?) -> IndexedCut? { cut.map { IndexedCut(total: $0.total, indices: $0.indices) } }
            return FormulaPartEdit(
                elements: [], names: cut(names), links: cut(links),
                numbers: moves.isEmpty
                    ? nil : LinkNumbers(moves: moves.map { LinkMove(old: $0[0], new: $0[1]) }, expected: expected))
        }
    }

    private static let script = """
        import base64, io, json, pathlib, re, sys, zipfile
        tools = pathlib.Path(sys.argv[1])
        sys.path[:0] = [str(tools), str(tools / "fixtures")]
        import name001_measure as M
        P = M.P
        out = []

        def count(raw, table):
            s = M.unescape(raw)
            n = 0
            for m in M.TOK.finditer(s):
                q = M.IN_QUOTES.match(m[3] or "")
                n += int(m[2] or (q and q[1]) or 0) in table
            return n

        def total(data, table):
            values = M.F_TEXT.findall(data) + [a or b for a, b in M.F_ATTR.findall(data)]
            return sum(count(v, table) for v in values)

        def add(name, source, result, table, expected, names=None, links=None):
            out.append(dict(name=name, source=base64.b64encode(source).decode(), result=base64.b64encode(result).decode(),
                            names=names, links=links, moves=sorted(table.items()), expected=expected))

        def cut(gone, n):
            return {"total": n, "indices": gone} if gone else None

        if sys.argv[2] == "plans":
            for path in sys.argv[3:]:
                p = M.plan(path)
                if not (p["names"] or p["links"]):
                    continue
                pkg = P.Package(path)
                book = M.Book(pkg)
                main = pkg.parts_ci[pkg.main.lower()]
                gone = {(n["sheet"], n["name"]) for n in p["names"]}
                table = p["renumber"]
                sheets = {k for k in book.sheet_of if k}
                with zipfile.ZipFile(io.BytesIO(M.apply(path, p))) as z:
                    for part in sorted(pkg.parts):
                        low = part.lower()
                        if part not in z.namelist() or low in sheets or not low.endswith((".xml", ".vml", ".dat")):
                            continue
                        a, b = pkg.read(part), z.read(part)
                        if part.lstrip("/") == "[Content_Types].xml" or a == b:
                            continue
                        label = pathlib.Path(path).name + ":" + part
                        if part == main:
                            bodies = [m[0][m[0].find(b">") + 1:m[0].rfind(b"</")] for m in M.DN.finditer(a)]
                            add(label, a, b, table, sum(count(x, table) for x in bodies),
                                cut([i for i, n in enumerate(book.names) if (n.scope, n.name) in gone], len(book.names)),
                                cut([i - 1 for i in sorted(p["links"])], len(book.order)))
                        else:
                            add(label, a, b, table, total(a, table))
        else:
            table = {2: 1, 3: 12, 12: 2}
            seen = set()
            for path in sys.argv[3:]:
                try:
                    z = zipfile.ZipFile(path)
                    parts = {n: z.read(n) for n in z.namelist() if n.lower().endswith((".xml", ".vml"))}
                except Exception:
                    continue
                for part, data in parts.items():
                    if re.search(rb"<(?:[\\w.-]+:)?(?:worksheet|workbook|macrosheet)\\b", data):
                        continue
                    if data[:2] in (b"\\xff\\xfe", b"\\xfe\\xff") or data in seen:
                        continue
                    seen.add(data)

                    def put(m):
                        k = 1 if m[1] is not None else 2
                        a = m.start(k) - m.start()
                        return m[0][:a] + b"[2]S!A1+'[12]a &amp; b'!A1+[3]!N+[4]!N+" + m[0][a:]
                    for pattern in (M.F_TEXT, M.F_ATTR):
                        data = pattern.sub(put, data)
                    n = total(data, table)
                    if n:
                        add(pathlib.Path(path).name + ":" + part, data, M.renumber_part(data, table), table, n)
        json.dump(out, sys.stdout)
        """

    private static func cases(_ mode: String, _ books: [URL]) throws -> [Case] {
        let tools = ExecutorReferenceTests.repository.appending(path: "Tools").path
        let (status, output) = ExecutorReferenceTests.python(
            ["python3", "-I", "-c", script, tools, mode] + books.map(\.path), input: Data())
        try #require(status == 0)
        return try JSONDecoder().decode([Case].self, from: output)
    }

    /// Parts of these fixtures with elements of other programs: their numbers are refused, not edited.
    private static let foreign = [
        "neg_user_data.xlsx:customXml/item1.xml", "pos_user_data.xlsx:customXml/item1.xml",
        "neg_new_part_data.xlsx:customXml/view.xml",
    ]

    private static func compare(_ cases: [Case], chunk: Int) {
        for item in cases {
            do {
                if foreign.contains(item.name) {
                    let source = String(decoding: item.source, as: UTF8.self)
                    #expect(refusal(item.edit, source) == .numberInUnknownPlace, "\(item.name)")
                    continue
                }
                let result = try apply(item.edit, to: [UInt8](item.source), chunk: chunk)
                #expect(result.bytes == [UInt8](item.result), "\(item.name)")
            } catch {
                Issue.record("\(item.name): \(error)")
            }
        }
    }

    @Test(.enabled(if: ExecutorReferenceTests.available)) func plansOfTheFixtures() throws {
        let cases = try Self.cases("plans", try Fixtures.files("NAME-001") + Fixtures.files("LINK-001"))
        #expect(cases.count >= 20)
        #expect(cases.contains { $0.names != nil && $0.links != nil && !$0.moves.isEmpty })
        #expect(cases.contains { $0.name.contains("drawing") })
        for chunk in [7, 1 << 20] { Self.compare(cases, chunk: chunk) }
    }

    @Test(.enabled(if: ExecutorReferenceTests.available)) func everyPartWithFormulas() throws {
        var books: [URL] = []
        for folder in try FileManager.default.contentsOfDirectory(atPath: Fixtures.root.path).sorted()
        where !folder.hasPrefix(".") && !folder.contains(".") {
            books += try Fixtures.files(folder)
        }
        let open = Fixtures.root.deletingLastPathComponent().appending(path: "Corpus/public")
        let found = FileManager.default.enumerator(at: open, includingPropertiesForKeys: nil)
        while let url = found?.nextObject() as? URL { books.append(url) }
        let cases = try Self.cases("forced", books.filter { $0.pathExtension.hasPrefix("xls") })
        for kind in ["/charts/", "/tables/", "/drawings/", ".vml"] {
            #expect(cases.contains { $0.name.contains(kind) }, "\(kind)")
        }
        Self.compare(cases, chunk: 1 << 20)
    }
}

// MARK: - the way of the executor

@Suite struct FormulaPartTransformerTests {
    private static let part = PartName(rawValue: "/xl/workbook.xml")
    private static let text = workbook(
        "<sheets><sheet name=\"S\" sheetId=\"1\" r:id=\"r1\"/></sheets>" + twoLinks + threeNames)

    /// `bufferLimit` 0 takes the streamed way.
    @Test(arguments: [nil, 0] as [Int64?]) func editsAreAppliedAndCounted(bufferLimit: Int64?) async throws {
        try await withFile(zip(smallWorkbook(workbook: Self.text)), extension: "xlsx") { url in
            let edit = edit(
                names: IndexedCut(total: 3, indices: [0]), links: IndexedCut(total: 2, indices: [0]),
                numbers: moves([2: 1], expected: 2))
            let (transformer, entry) = try await transformer(edit, url, bufferLimit)
            #expect(transformer.actions[entry] == .replace(onlyIfSmaller: false))
            let expected = try apply(edit, to: Self.text)
            switch try await transformer.replacement(entry) {
            case .compressed(_, let crc, let size):
                #expect(bufferLimit == nil)
                #expect(crc == PartChecksum.crc32(expected.bytes))
                #expect(size == UInt64(expected.bytes.count))
            case .stream(let produce):
                #expect(bufferLimit == 0)
                let summary = try produce(CountingSink())
                #expect(summary.crc32 == PartChecksum.crc32(expected.bytes))
                #expect(summary.uncompressedSize == UInt64(expected.bytes.count))
            }
            #expect(transformer.formulaTallies[entry] == expected.tally)
        }
    }

    @Test func aRefusedEditIsAPlanError() async throws {
        try await withFile(zip(smallWorkbook(workbook: Self.text)), extension: "xlsx") { url in
            let (transformer, entry) = try await transformer(edit(numbers: moves([2: 1], expected: 3)), url, nil)
            let part = try #require(Self.part)
            await #expect(throws: ExecutionError.plan(.spliceFailed(part: part, .countsDiffer))) {
                _ = try await transformer.replacement(entry)
            }
            #expect(transformer.formulaTallies[entry] == nil)
        }
    }

    private func transformer(
        _ edit: FormulaPartEdit, _ url: URL, _ bufferLimit: Int64?
    ) async throws -> (PartTransformer, Int) {
        let found = await preflight(url, limits: ReadLimits(), log: QuietLog())
        let package = try #require(found.package as? ZipPackage)
        let writer = ZipWriter(source: package.file, index: package.index)
        let part = try #require(Self.part)
        let plan = ExecutionPlan(
            selected: [], changes: [PlannedChange(part: part, action: .editFormulas(edit), contributions: [])],
            scope: .full, requiredConfirmations: [])
        let transformer =
            if let bufferLimit {
                try PartTransformer(
                    plan: plan, package: package, xmlLimits: ReadLimits(), writer: writer, bufferLimit: bufferLimit)
            } else {
                try PartTransformer(plan: plan, package: package, xmlLimits: ReadLimits(), writer: writer)
            }
        return (transformer, try #require(writer.entry(of: part)))
    }
}
