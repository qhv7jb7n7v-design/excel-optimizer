import Foundation
import Testing

@testable import XLCore

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
private let id = FixID(.badAddress, 1)

private func cell(_ address: String, _ field: CellField) throws -> ContentSite {
    let bytes = Array(address.utf8)
    let found = try #require(bytes.withUnsafeBufferPointer { XMLCellAddress($0) })
    return .cell(try #require(CellAddress(row: found.row, column: found.column)), field)
}

private func node(_ steps: (String, Int)...) -> ContentSite { .node(steps.map { NodeStep($0.0, $0.1) }) }

private typealias Change = (site: ContentSite, operation: ContentOperation)

/// `edits` in the order of a plan: nodes first.
private func cut(_ text: String, _ edits: [Change], encoding: String.Encoding = .utf8, move: Int64 = 1 << 20) throws
    -> String
{
    let bytes = [UInt8](try #require(text.data(using: encoding)))
    let planned = edits.map { PlannedContentEdit(site: $0.site, operation: $0.operation, fix: id) }
    let list = try ContentCutter.locate(planned, limits: ReadLimits(), maximumMove: move) { MemoryByteSource(bytes) }
    return String(decoding: try patched(bytes, list), as: UTF8.self)
}

private func patched(_ bytes: [UInt8], _ list: SplicePatchList) throws -> [UInt8] {
    let source = PatchedSource(MemoryByteSource(bytes), patches: list)
    var result: [UInt8] = []
    var buffer = [UInt8](repeating: 0, count: 1000)
    while true {
        let count = try buffer.withUnsafeMutableBytes { try source.read(into: $0) }
        if count == 0 { return result }
        result += buffer[..<count]
    }
}

private func sheet(_ rows: String, after: String = "") -> String {
    "<worksheet xmlns=\"\(main)\"><sheetData>\(rows)</sheetData>\(after)</worksheet>"
}

struct ContentCutterTests {
    // MARK: cells

    @Test func fieldsOfACellChangeAlone() throws {
        let old =
            "<row r=\"2\"><c r=\"A2\" s='4' t=\"n\" ><f t=\"shared\" si=\"0\">A1&lt;2</f><v>NaN</v></c><c r=\"B2\"/></row>"
        let cases: [([Change], String)] = [
            (
                [(try cell("A2", .formula), .setText("A3&\"x\""))],
                "<c r=\"A2\" s='4' t=\"n\" ><f t=\"shared\" si=\"0\">A3&amp;\"x\"</f><v>NaN</v></c>"
            ),
            (
                [(try cell("A2", .formula), .setFormula("1<2"))],
                "<c r=\"A2\" s='4' t=\"n\" ><f>1&lt;2</f><v>NaN</v></c>"
            ),
            (
                [(try cell("A2", .formula), .setArrayFormula("1<2"))],
                "<c r=\"A2\" s='4' t=\"n\" ><f t=\"array\" ref=\"A2\">1&lt;2</f><v>NaN</v></c>"
            ),
            ([(try cell("A2", .formula), .remove)], "<c r=\"A2\" s='4' t=\"n\" ><v>NaN</v></c>"),
            (
                [(try cell("A2", .value), .setText("#NUM!")), (try cell("A2", .type), .setText("e"))],
                "<c r=\"A2\" s='4' t=\"e\" ><f t=\"shared\" si=\"0\">A1&lt;2</f><v>#NUM!</v></c>"
            ),
            (
                [(try cell("A2", .type), .remove), (try cell("A2", .value), .remove)],
                "<c r=\"A2\" s='4' ><f t=\"shared\" si=\"0\">A1&lt;2</f></c>"
            ),
            ([(try cell("A2", .content), .remove)], "<c r=\"A2\" s='4'/>"),
            (
                [(try cell("A2", .content), .setInlineString("a & b "))],
                "<c r=\"A2\" s='4' t=\"inlineStr\"><is><t xml:space=\"preserve\">a &amp; b </t></is></c>"
            ),
        ]
        for (edits, new) in cases {
            #expect(try cut(sheet(old), edits) == sheet("<row r=\"2\">\(new)<c r=\"B2\"/></row>"))
        }
        #expect(
            try cut(sheet(old), [(try cell("B2", .type), .setText("s"))])
                == sheet(old.replacingOccurrences(of: "<c r=\"B2\"/>", with: "<c r=\"B2\" t=\"s\"/>")))
    }

    @Test func aMissingCellIsAddedInItsPlace() throws {
        let rows = "<row r=\"2\"><c r=\"B2\"/>\n<c r=\"D2\"/></row><row r=\"4\"/>"
        let text = ContentOperation.setInlineString("x")
        func new(_ address: String) -> String { "<c r=\"\(address)\" t=\"inlineStr\"><is><t>x</t></is></c>" }
        let edits = try ["A2", "C2", "E2", "F2", "B4", "A1", "C3", "B3", "A9"].map { address -> Change in
            (try cell(address, .content), text)
        }
        let wanted =
            "<row r=\"1\">\(new("A1"))</row><row r=\"2\">\(new("A2"))<c r=\"B2\"/>\(new("C2"))\n<c r=\"D2\"/>"
            + "\(new("E2"))\(new("F2"))</row><row r=\"3\">\(new("B3"))\(new("C3"))</row>"
            + "<row r=\"4\">\(new("B4"))</row><row r=\"9\">\(new("A9"))</row>"
        #expect(try cut(sheet(rows), edits) == sheet(wanted))
        let empty = "<x:worksheet xmlns:x=\"\(main)\"><x:sheetData/></x:worksheet>"
        #expect(
            try cut(empty, [edits[0]]) == "<x:worksheet xmlns:x=\"\(main)\"><x:sheetData><x:row r=\"2\">"
                + "<x:c r=\"A2\" t=\"inlineStr\"><x:is><x:t>x</x:t></x:is></x:c></x:row></x:sheetData></x:worksheet>")
    }

    @Test func aSheetThatDiffersFromThePlanIsRefused() throws {
        let whole = sheet("<row r=\"1\"><c r=\"A1\"><v>1</v></c></row>")
        let absent: [Change] = [
            (try cell("A1", .formula), .remove), (try cell("A1", .formula), .setFormula("B1")),
            (try cell("A1", .type), .remove), (try cell("B1", .value), .setText("1")),
            (try cell("B1", .content), .remove), (try cell("A7", .value), .setText("1")),
        ]
        for change in absent {
            #expect(throws: ContentCutError.fix(id, .sourceDiffers), "\(change)") { try cut(whole, [change]) }
        }
        let text = (site: try cell("B1", .content), operation: ContentOperation.setInlineString("x"))
        let value = (site: try cell("A1", .value), operation: ContentOperation.setText("2"))
        let unclear = [
            (sheet("<row r=\"1\"><c r=\"C1\"/><c r=\"A1\"/></row>"), text),  // no certain gap
            (sheet("<row r=\"1\"><c/></row>"), text), (sheet("<row r=\"2\"/><row/>"), text),
            (sheet("<row r=\"3\"/><row r=\"2\"/>"), text),
            (sheet("<row r=\"1\"><c r=\"A1\"><v>1</v></c><c r=\"A1\"/></row>"), value),
            (sheet("<row r=\"1\"><c r=\"A1\"><v>1</v></c></row><row r=\"1\"/>"), value),
            (sheet("<row r=\"1\"><c r=\"A2\"><v>1</v></c></row>"), value),
            ("<worksheet xmlns=\"\(main)\"/>", text), ("<a><sheetData/></a>", text),
        ]
        for (index, (source, change)) in unclear.enumerated() {
            #expect(throws: ContentCutError.fix(id, .sourceDiffers), "\(index)") { try cut(source, [change]) }
        }
        // a cell without an address follows the one before it
        #expect(try cut(sheet("<row><c><v>1</v></c></row>"), [value]) == sheet("<row><c><v>2</v></c></row>"))
    }

    @Test func aCellAndANodeOfTheSameBytesAreRefused() throws {
        let source = sheet("<row r=\"1\"><c r=\"A1\"><v>1</v></c></row>")
        let value: Change = (try cell("A1", .value), .setText("2"))
        let new: Change = (try cell("B1", .content), .setInlineString("x"))
        let ht = XMLName(nil, "ht")
        let row = node(("sheetData", 0), ("row", 0))
        let element = try #require(SmallElement(XMLName(.spreadsheetML, "c")))
        let pairs: [[Change]] = [
            [(node(("sheetData", 0)), .remove), value], [(row, .setText("")), value],
            [(node(("sheetData", 0), ("row", 0), ("c", 0)), .setAttribute(ht, "1")), value],
            [(node(("sheetData", 0), ("row", 0), ("c", 0), ("v", 0)), .remove), value],
            [(row, .reorder([0])), new], [(row, .insert(element, before: 1)), new], [(row, .remove), new],
        ]
        for (index, pair) in pairs.enumerated() {
            #expect(throws: ContentCutError.fix(id, .sameSite), "\(index)") { try cut(source, pair) }
        }
        // the row and a cell of it are two places
        #expect(
            try cut(source, [(row, .setAttribute(ht, "9")), value])
                == sheet("<row r=\"1\" ht=\"9\"><c r=\"A1\"><v>2</v></c></row>"))
    }

    // MARK: nodes

    @Test func nodesChangeAtTheirNumbers() throws {
        let source = "<a><b k='1' l=\"2\"/><!-- note --><c>old</c> <d><e/>x</d></a>"
        let k = XMLName(nil, "k")
        let cases: [([Change], String)] = [
            (
                [(node(("b", 0)), .setAttribute(k, "it's"))],
                "<a><b k='it&#39;s' l=\"2\"/><!-- note --><c>old</c> <d><e/>x</d></a>"
            ),
            ([(node(("b", 0)), .setAttribute(k, nil))], "<a><b l=\"2\"/><!-- note --><c>old</c> <d><e/>x</d></a>"),
            (
                [
                    (node(("b", 0)), .setAttribute(XMLName(nil, "m"), "\"")), (node(("b", 0)), .setText("t")),
                    (node(("c", 1)), .setText("")), (node(("d", 2)), .setText("z")),
                ], "<a><b k='1' l=\"2\" m=\"&quot;\">t</b><!-- note --><c></c> <d>z</d></a>"
            ),
            (
                [(node(("c", 1)), .remove), (node(("d", 2), ("e", 0)), .setText("y"))],
                "<a><b k='1' l=\"2\"/><!-- note --> <d><e>y</e>x</d></a>"
            ),
            (
                [(node(), .setAttribute(k, "1"))],
                "<a k=\"1\"><b k='1' l=\"2\"/><!-- note --><c>old</c> <d><e/>x</d></a>"
            ),
        ]
        for (edits, wanted) in cases { #expect(try cut(source, edits) == wanted) }
        #expect(try cut("<a><!-- no --><![CDATA[x]]></a>", [(node(), .setText("1"))]) == "<a>1</a>")

        let differing: [Change] = [
            (node(("c", 0)), .remove), (node(("b", 3)), .remove), (node(("b", 0), ("x", 0)), .remove),
            (node(("b", 0)), .setAttribute(XMLName(nil, "z"), nil)), (node(), .reorder([1, 0])),
            (node(), .reorder([3, 2, 1, 0])),
        ]
        for change in differing {
            #expect(throws: ContentCutError.fix(id, .sourceDiffers), "\(change)") { try cut(source, [change]) }
        }
        for change: Change in [(node(("c", 1)), .setText("\u{1}")), (node(("b", 0)), .setAttribute(k, "\u{FFFF}"))] {
            #expect(throws: ContentCutError.fix(id, .unfitOperation)) { try cut(source, [change]) }
        }
    }

    @Test func outerSpaceOfATextIsKept() throws {
        let start = "<x:sst xmlns:x=\"\(main)\" xmlns:a=\"urn:a\"><x:si>"
        let end = "</x:si></x:sst>"
        let said = " xml:space=\"preserve\""
        let site = node(("si", 0), ("t", 0))
        let cases = [
            ("<x:t>old</x:t>", "a ", "<x:t\(said)>a </x:t>"), ("<x:t/>", "\na", "<x:t\(said)>\na</x:t>"),
            ("<x:t>old</x:t>", "a\r", "<x:t\(said)>a&#13;</x:t>"), ("<x:t >old</x:t>", "a b", "<x:t >a b</x:t>"),
            ("<x:t\(said)>old</x:t>", "a ", "<x:t\(said)>a </x:t>"),
            ("<x:t xml:space='default'>old</x:t>", " a", "<x:t xml:space='default'> a</x:t>"),
            ("<a:t>old</a:t>", "a ", "<a:t>a </a:t>"), ("<x:t>old</x:t>", "", "<x:t></x:t>"),
        ]
        for (old, text, new) in cases {
            #expect(try cut(start + old + end, [(site, .setText(text))]) == start + new + end, "\(old)")
        }
        // with another attribute
        #expect(
            try cut(
                "\(start)<x:t k=\"1\">old</x:t>\(end)",
                [(site, .setAttribute(XMLName(nil, "k"), "2")), (site, .setText(" "))])
                == "\(start)<x:t k=\"2\"\(said)> </x:t>\(end)")
    }

    @Test func newElementsTakeThePrefixesInForce() throws {
        let element = try #require(
            SmallElement(
                XMLName(.spreadsheetML, "definedName"),
                [.init(XMLName(nil, "name"), "a\"b"), .init(XMLName(.officeRelationships, "id"), "r1")], text: "1<2"))
        let parent = try #require(SmallElement(XMLName(.spreadsheetML, "names"), children: [element]))
        let r = "xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\""
        func new(_ p: String) -> String {
            "<\(p)definedName name=\"a&quot;b\" r:id=\"r1\">1&lt;2</\(p)definedName>"
        }
        for (space, p) in [("xmlns", ""), ("xmlns:x", "x:")] {
            func book(_ body: String) -> String { "<\(p)workbook \(space)=\"\(main)\" \(r)>\(body)</\(p)workbook>" }
            #expect(
                try cut(
                    book("<\(p)a/> <\(p)b/>"),
                    [
                        (node(), .insert(element, before: 2)), (node(), .insert(parent, before: 1)),
                        (node(), .insert(element, before: 0)), (node(), .insert(element, before: 1)),
                    ])
                    == book("\(new(p))<\(p)a/><\(p)names>\(new(p))</\(p)names>\(new(p)) <\(p)b/>\(new(p))"))
            #expect(
                try cut(book("<\(p)a/>"), [(node(("a", 0)), .insert(element, before: 0))])
                    == book("<\(p)a>\(new(p))</\(p)a>"))
        }
        for (text, before) in [("<a/>", 0), ("<a xmlns=\"\(main)\"/>", 0), ("<a xmlns=\"\(main)\" \(r)/>", 1)] {
            #expect(throws: ContentCutError.fix(id, .sourceDiffers)) {
                try cut(text, [(node(), .insert(element, before: before))])
            }
        }
    }

    @Test func aNewOrderMovesAsLittleAsItCanWithTheEditsInside() throws {
        let source = "<a><b/>\n<c>1</c><big>\(String(repeating: "x", count: 50))<i/></big><d k=\"1\"/></a>"
        let big = "<big>\(String(repeating: "x", count: 50))<i/></big>"
        #expect(try cut(source, [(node(), .reorder([3, 2, 1, 0]))]) == "<a><d k=\"1\"/>\n\(big)<c>1</c><b/></a>")
        let edits: [Change] = [
            (node(), .reorder([2, 3, 1, 0])), (node(("b", 0)), .remove), (node(("c", 1)), .setText("2")),
            (node(("big", 2), ("i", 0)), .setText("3")), (node(("d", 3)), .setAttribute(XMLName(nil, "k"), "4")),
        ]
        #expect(
            try cut(source, edits)
                == "<a>\n<big>\(String(repeating: "x", count: 50))<i>3</i></big><d k=\"4\"/><c>2</c></a>")
        // an order inside a moved element
        let nested = "<a><b><p/><q/><r/></b><c>\(String(repeating: "x", count: 50))</c></a>"
        #expect(
            try cut(nested, [(node(), .reorder([1, 0])), (node(("b", 0)), .reorder([2, 0, 1]))])
                == "<a><c>\(String(repeating: "x", count: 50))</c><b><r/><p/><q/></b></a>")
        #expect(throws: ContentCutError.tooLarge) { try cut(nested, [(node(), .reorder([1, 0]))], move: 10) }
    }

    @Test func randomOrdersAreAsAsked() throws {
        var random = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            let count = Int.random(in: 1...12, using: &random)
            let children = (0..<count).map { "<c\($0)>\(String(repeating: "x", count: .random(in: 0...9)))</c\($0)>" }
            let order = Array(0..<count).shuffled(using: &random)
            #expect(
                try cut("<a>\(children.joined())</a>", [(node(), .reorder(order))])
                    == "<a>\(order.map { children[$0] }.joined())</a>", "\(order)")
        }
    }

    @Test func anElementChangesItsNamespaceAlone() throws {
        let start = "<r xmlns=\"urn:r\" xmlns:a=\"urn:a\" xmlns:b=\"urn:b\">"
        let source = "\(start)<a:g a:k=\"1\"><a:h/><a:j>1</a:j ></a:g><a:g/></r>"
        #expect(
            try cut(
                source, [(node(("g", 0)), .setNamespace("urn:b")), (node(("g", 0), ("j", 1)), .setNamespace("urn:b"))])
                == "\(start)<b:g a:k=\"1\"><a:h/><b:j>1</b:j ></b:g><a:g/></r>")
        #expect(try cut(source, [(node(("g", 1)), .setNamespace("urn:r"))]).hasSuffix("</a:g><g/></r>"))
        for uri in ["urn:c", "urn:a"] {
            #expect(throws: ContentCutError.fix(id, .sourceDiffers)) {
                try cut(source, [(node(("g", 0)), .setNamespace(uri))])
            }
        }
        // the prefix means something else there
        let shadowed = "<r xmlns:a=\"urn:a\" xmlns:b=\"urn:b\"><a:g xmlns:b=\"urn:c\"/></r>"
        #expect(throws: ContentCutError.fix(id, .sourceDiffers)) {
            try cut(shadowed, [(node(("g", 0)), .setNamespace("urn:b"))])
        }
    }

    @Test func onlyUTF8IsEdited() throws {
        let edit: Change = (node(), .setText("1"))
        #expect(throws: ContentCutError.splice(.unsupportedEncoding)) {
            try cut("<?xml version=\"1.0\" encoding=\"UTF-16\"?><a/>", [edit], encoding: .utf16)
        }
        #expect(throws: ContentCutError.splice(.unsupportedEncoding)) {
            try cut("<?xml version=\"1.0\" encoding=\"windows-1251\"?><a/>", [edit])
        }
        #expect(try cut("\u{FEFF}<a/>", [edit]) == "\u{FEFF}<a>1</a>")
    }

    // MARK: with the planner and the writer

    @Test func thePartsGoIntoTheCopyBufferedAndStreamed() async throws {
        let old = sheet("<row r=\"1\"><c r=\"A1\"><v>1</v></c></row>")
        let part = PartName(rawValue: "/xl/worksheets/sheet1.xml")
        let fix = ContentFix(
            id: id, place: .workbook, loss: .formula,
            edits: [ContentEdit(part: part, site: try cell("A1", .value), operation: .setText("22"))])
        for limit in [Int64(1) << 20, 10] {
            try await withFile(zip(smallWorkbook(sheet: old)), extension: "xlsx") { url in
                let source = await preflight(url, limits: ReadLimits(), log: SilentLog())
                let package = try #require(source.package as? ZipPackage)
                let plan = try ContentPlanner(source).plan(ContentProposal(fixes: [fix]), mode: .repair)
                let cuts = try ContentCutter.locate(plan, in: package, limits: ReadLimits())
                let writer = ZipWriter(source: package.file, index: package.index)
                let transformer = try PartTransformer(
                    content: cuts, package: package, xmlLimits: ReadLimits(), writer: writer, bufferLimit: limit)
                let sink = MemorySink()
                _ = try await writer.write(
                    to: sink, actions: transformer.actions, replacement: { try await transformer.replacement($0) })
                try await withFile(sink.bytes, extension: "xlsx") { copy in
                    let result = await preflight(copy, limits: ReadLimits(), log: SilentLog())
                    let bytes = try #require(result.package).stream(part).readAll(maxBytes: 1 << 20)
                    #expect(String(decoding: bytes, as: UTF8.self) == old.replacingOccurrences(of: ">1<", with: ">22<"))
                }
                let wrong = ContentFix(
                    id: id, place: .workbook, loss: .formula,
                    edits: [ContentEdit(part: part, site: try cell("A1", .formula), operation: .setText("22"))])
                let other = try ContentPlanner(source).plan(ContentProposal(fixes: [wrong]), mode: .repair)
                #expect(throws: ContentError.invalidFix(id, .sourceDiffers)) {
                    try ContentCutter.locate(other, in: package, limits: ReadLimits())
                }
            }
        }
    }
}

private final class MemorySink: ByteSink {
    private(set) var bytes: [UInt8] = []
    var bytesWritten: Int64 { Int64(bytes.count) }
    func write(_ new: UnsafeRawBufferPointer) throws { bytes += new }
}
