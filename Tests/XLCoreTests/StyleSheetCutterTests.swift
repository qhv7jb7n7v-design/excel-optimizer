import Foundation
import Testing

@testable import XLCore
@testable import XLPackage

// The cuts of STYLE-003 and STYLE-002 in `xl/styles.xml` (design 5.2, 4.2; ADR-0014): what they change to the byte, and
// what they refuse.

private let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"

private func cut(_ total: Int, _ indices: UInt32...) -> IndexedCut { IndexedCut(total: total, indices: indices) }

private func moves(_ expected: Int, _ moves: NumberMove...) -> NumberMoves {
    NumberMoves(moves: moves, expected: expected)
}

private func move(_ old: UInt32, _ new: UInt32, merge: Bool = false) -> NumberMove {
    NumberMove(old: old, new: new, isMerge: merge)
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

private func apply(
    _ edit: StyleSheetEdit, to text: String, chunk: Int = 1 << 20
) throws -> (text: String, tally: StyleSheetTally) {
    let bytes = Array(text.utf8)
    let cut = try StyleSheetCutter.locate(edit, in: Pieces(bytes, size: chunk), limits: ReadLimits())
    let source = PatchedSource(MemoryByteSource(bytes), patches: cut.patches)
    var result: [UInt8] = []
    var buffer = [UInt8](repeating: 0, count: 65_536)
    while true {
        let count = try buffer.withUnsafeMutableBytes { try source.read(into: $0) }
        if count == 0 { break }
        result += buffer[..<count]
    }
    #expect(source.spliceFailure == nil)
    #expect(Int64(result.count - bytes.count) == cut.patches.sizeChange)
    return (String(decoding: result, as: UTF8.self), cut.tally)
}

/// The error, or nil if the edit went through.
private func refusal(_ edit: StyleSheetEdit, _ bytes: [UInt8], patchLimit: Int = 100) -> StyleSheetCutError? {
    do throws(StyleSheetCutError) {
        _ = try StyleSheetCutter.locate(
            edit, in: MemoryByteSource(bytes), limits: ReadLimits(), patchLimit: patchLimit)
        return nil
    } catch {
        return error
    }
}

private func refusal(_ edit: StyleSheetEdit, _ text: String) -> StyleSheetCutError? {
    refusal(edit, Array(text.utf8))
}

/// Four samples; the formats are on 0, 2 and 3, the names on each. Nothing here is written as Excel would.
private let sheet = """
    <?xml version="1.0" encoding="UTF-8"?>\r
    <!-- xfId="2" --><styleSheet xmlns="\(main)" xmlns:x="urn:x"><fonts count='1'><font/></fonts>
    <cellStyleXfs count="4" x:count="4">
      <xf fontId="0"/>
      <!-- the one that goes --><xf fontId="1" ><alignment/></xf>\t<xf  fontId='2'/>
      <xf fontId="3"></xf>
    </cellStyleXfs>
    <cellXfs count="4"><xf fontId="9"/><xf xfId = '2' x:xfId="2" fontId="2"><protection/></xf><xf fontId="3" xfId="3"
    /><xf xfId="0"/></cellXfs>
    <cellStyles x:a="&lt;" count='4'><cellStyle xfId="3" name="C &amp; D"/>
    <cellStyle name="Gone" xfId="1"/><cellStyle name="B" xfId="2" ><extLst><ext uri="u" xfId="2"/></extLst></cellStyle>
    <cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>
    <dxfs count="4"/><extLst><ext uri="v"><x:y xfId="2" count="4"/></ext></extLst></styleSheet>
    <!-- end -->
    """

private let sheetEdit = StyleSheetEdit(
    names: cut(4, 1), samples: cut(4, 1), sampleMoves: moves(4, move(2, 1), move(3, 2)))

@Suite struct StyleSheetCutterTests {
    @Test(arguments: [1, 2, 3, 17, 64, 1 << 20])
    func onlyWhatIsNamedChanges(chunk: Int) throws {
        let result = try apply(sheetEdit, to: sheet, chunk: chunk)
        var expected = sheet
        for (old, new) in [
            (#"<cellStyleXfs count="4""#, #"<cellStyleXfs count="3""#),
            (#"<xf fontId="1" ><alignment/></xf>"#, ""),
            ("xfId = '2'", "xfId = '1'"), (#"fontId="3" xfId="3""#, #"fontId="3" xfId="2""#),
            (#"x:a="&lt;" count='4'"#, #"x:a="&lt;" count='3'"#), (#"xfId="3" name"#, #"xfId="2" name"#),
            (#"<cellStyle name="Gone" xfId="1"/>"#, ""), (#"name="B" xfId="2""#, #"name="B" xfId="1""#),
        ] {
            #expect(expected.components(separatedBy: old).count == 2, "\(old)")
            expected = expected.replacing(old, with: new)
        }
        #expect(result.text == expected)
        var tally = StyleSheetTally()
        tally.names = [33]
        tally.samples = [33]
        tally.numbers = 4
        #expect(result.tally == tally)
    }

    @Test func aPrefixAndNoCount() throws {
        let source =
            "<m:styleSheet xmlns:m='\(main)' xmlns='urn:other'><xf xfId='1'/><m:cellStyleXfs><m:xf/><m:xf/><m:xf/>"
            + "</m:cellStyleXfs><m:cellXfs><m:xf xfId='2'/></m:cellXfs><m:cellStyles><m:cellStyle/>"
            + "<m:cellStyle xfId='1'></m:cellStyle></m:cellStyles></m:styleSheet>"
        let edit = StyleSheetEdit(names: cut(2, 1), samples: cut(3, 1), sampleMoves: moves(1, move(2, 1)))
        #expect(
            try apply(edit, to: source).text
                == source.replacing("<m:xf/><m:xf/><m:xf/>", with: "<m:xf/><m:xf/>")
                .replacing("<m:cellStyle xfId='1'></m:cellStyle>", with: "")
                .replacing("<m:xf xfId='2'/>", with: "<m:xf xfId='1'/>"))
    }

    @Test(arguments: ["7", "", " 2 ", "&#50;", "x"])
    func aWrongCountBecomesRight(count: String) throws {
        let source = small(names: #"<cellStyle xfId="0"/><cellStyle xfId="1"/>"#, count: count)
        let edit = StyleSheetEdit(names: cut(2, 1), samples: cut(2, 1))
        #expect(
            try apply(edit, to: source).text
                == small(samples: "<xf/>", names: #"<cellStyle xfId="0"/>"#, count: "1"))
    }

    /// 5 and 6 become 12, 13 becomes 12: other samples and longer numbers, and what only moved up.
    @Test func numbersMayGrow() throws {
        let numbers = (0..<14).map { "<xf xfId=\"\($0)\"/>" }.joined()
        let source = small(
            samples: String(repeating: "<xf/>", count: 14), formats: numbers + #"<xf xfId="5"/>"#,
            names: #"<cellStyle xfId="0"/><cellStyle xfId="5"/><cellStyle xfId="13"/>"#)
        var list = (6..<14).map { move($0, $0 - 1) }
        list.insert(move(5, 12, merge: true), at: 0)
        let edit = StyleSheetEdit(
            names: cut(3, 1), samples: cut(14, 5), sampleMoves: NumberMoves(moves: list, expected: 12))
        let result = try apply(edit, to: source)
        let after = [0, 1, 2, 3, 4, 12, 5, 6, 7, 8, 9, 10, 11, 12, 12].map { "<xf xfId=\"\($0)\"/>" }.joined()
        #expect(result.text.contains("<cellXfs>\(after)</cellXfs>"))
        #expect(result.text.contains(#"<cellStyle xfId="0"/><cellStyle xfId="12"/></cellStyles>"#))
        #expect(result.tally.mergeGrowth == 2)
        #expect(result.tally.shiftGrowth == -1)  // 10 became 9
        #expect(result.tally.numbers == 12)
    }

    // MARK: refusals

    static let edit = StyleSheetEdit(names: cut(3, 1), samples: cut(3, 1), sampleMoves: moves(2, move(2, 1)))
    static let good = small(
        samples: "<xf/><xf/><xf/>", formats: #"<xf xfId="2"/>"#,
        names: #"<cellStyle xfId="0"/><cellStyle xfId="1"/><cellStyle xfId="2"/>"#)

    @Test(arguments: [" 2 ", "+2", "4294967296", "4294967298", "", "2.0", "0x2", "-1", "00000000002", "&#50;", "٢"])
    func aNumberIsPlainDigits(value: String) {
        #expect(refusal(Self.edit, Self.good) == nil)
        let format = Self.good.replacing(#"<xf xfId="2"/>"#, with: "<xf xfId=\"\(value)\"/>")
        let name = Self.good.replacing(#"<cellStyle xfId="2"/>"#, with: "<cellStyle xfId=\"\(value)\"/>")
        #expect(refusal(Self.edit, format) == .invalidNumber)
        #expect(refusal(Self.edit, name) == .invalidNumber)
    }

    @Test func aNumberOfAMegabyte() {
        let long = String(repeating: "2", count: 1 << 20)
        #expect(refusal(Self.edit, Self.good.replacing(#"<xf xfId="2""#, with: "<xf xfId=\"\(long)\"")) != nil)
        let name = Self.good.replacing("<cellStyle xfId=\"1\"", with: "<cellStyle name=\"\(long)\" xfId=\"1\"")
        #expect(refusal(Self.edit, name) == nil)
    }

    static let damages: [(String, String, StyleSheetCutError)] = [
        // past the samples
        (#"<xf xfId="2"/>"#, #"<xf xfId="2"/><xf xfId="3"/>"#, .invalidNumber),
        // what stays is on the sample that goes
        (#"<xf xfId="2"/>"#, #"<xf xfId="2"/><xf xfId="1"/>"#, .sampleInUse),
        (#"<cellStyle xfId="0"/>"#, #"<cellStyle xfId="1"/>"#, .sampleInUse),
        // one more or less than the plan knows
        (#"<xf xfId="2"/>"#, #"<xf xfId="2"/><xf xfId="2"/>"#, .countsDiffer),
        (#"<xf xfId="2"/>"#, "<xf/>", .countsDiffer),
        ("<xf/><xf/><xf/>", "<xf/><xf/><xf/><xf/>", .countsDiffer),
        (#"<cellStyle xfId="2"/>"#, #"<cellStyle xfId="2"/><cellStyle/>"#, .countsDiffer),
        (#"<cellStyle xfId="2"/>"#, "", .countsDiffer),
        // lists twice, elsewhere, with something else in them
        ("<cellXfs>", "<cellXfs></cellXfs><cellXfs>", .unexpectedMarkup),
        ("</cellStyles>", "</cellStyles><cellStyles/>", .unexpectedMarkup),
        ("<cellXfs>", "<cellStyleXfs/><cellXfs>", .unexpectedMarkup),
        ("</styleSheet>", "<extLst><cellXfs/></extLst></styleSheet>", .unexpectedMarkup),
        ("</styleSheet>", "<extLst><xf/></extLst></styleSheet>", .unexpectedMarkup),
        ("</styleSheet>", "<cellStyle/></styleSheet>", .unexpectedMarkup),
        (#"<xf xfId="2"/>"#, #"<xf xfId="2"><xf/></xf>"#, .unexpectedMarkup),
        (#"<xf xfId="2"/>"#, #"<cellStyle/><xf xfId="2"/>"#, .unexpectedMarkup),
        ("<cellStyles>", #"<cellStyles><c:AlternateContent xmlns:c="urn:c"/>"#, .unexpectedMarkup),
        ("<xf/><xf/><xf/>", #"<xf/><xf/><xf/><xf xmlns="urn:c"/>"#, .unexpectedMarkup),
        ("<xf/><xf/><xf/>", #"<xf/><xf/><xf xfId="0"/>"#, .unexpectedMarkup),
        (#"<cellStyle xfId="1"/>"#, #"<cellStyle xfId="1"><extLst/></cellStyle>"#, .unexpectedMarkup),
        (#"<cellStyle xfId="1"/>"#, #"<cellStyle xfId="1"><?p x?></cellStyle>"#, .unexpectedMarkup),
        (#"<cellStyle xfId="1"/>"#, #"<cellStyle xfId="1">&#32;</cellStyle>"#, .unexpectedMarkup),
        ("styleSheet", "sheet", .unexpectedMarkup), (main, "urn:main", .unexpectedMarkup),
    ]

    @Test(arguments: damages)
    func whatThePlanDoesNotKnowIsRefused(_ old: String, _ new: String, _ error: StyleSheetCutError) {
        let source = Self.good.replacing(old, with: new)
        #expect(source != Self.good)
        #expect(refusal(Self.edit, source) == error)
    }

    static let strange = [
        "<xf><extLst/></xf>", "<xf><alignment/><extLst><ext uri=\"u\"/></extLst></xf>", "<xf new=\"1\"/>",
        "<xf xmlns:n=\"urn:n\" n:fontId=\"1\"/>", "<xf><alignment new=\"1\"/></xf>",
        "<xf><protection fontId=\"1\"/></xf>",
        "<xf><new/></xf>", "<xf><protection><alignment/></protection></xf>", "<xf>text</xf>",
        "<xf><n:alignment xmlns:n=\"urn:n\"/></xf>",
        "<xf><?p x?></xf>", "<xf>&#32;</xf>", "<xf><alignment/><![CDATA[ ]]></xf>", "<xf><!-- a --><?p x?></xf>",
    ]

    /// It would be gone with the sample. A sample that stays may hold anything.
    @Test(arguments: strange)
    func aSampleWithUnknownContentDoesNotGo(sample: String) {
        func source(_ samples: String) -> String { Self.good.replacing("<xf/><xf/><xf/>", with: samples) }
        #expect(refusal(Self.edit, source("<xf/>\(sample)<xf/>")) == .unexpectedMarkup)
        #expect(refusal(Self.edit, source("\(sample)<xf/>\(sample)")) == nil)
        let plain =
            #"<xf numFmtId="0" fontId="1" fillId="0" borderId="0" applyFont="1" quotePrefix="1"> <alignment "#
            + #"horizontal="left" wrapText="1"/><protection locked="0"/></xf>"#
        #expect(refusal(Self.edit, source("<xf/>\(plain)<xf/>")) == nil)
    }

    @Test func anotherEncodingIsRefused() {
        let utf16: [UInt8] = [0xFF, 0xFE] + Self.good.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
        #expect(refusal(Self.edit, utf16) == .splice(.unsupportedEncoding))
        let declared = #"<?xml version="1.0" encoding="windows-1251"?>"# + Self.good
        #expect(refusal(Self.edit, declared) == .splice(.unsupportedEncoding))
    }

    @Test func brokenXMLIsRefused() {
        for source in ["", String(Self.good.dropLast(3)), Self.good.replacing("</cellStyles>", with: "")] {
            let error = refusal(Self.edit, source)
            guard case .splice(.read)? = error else {
                Issue.record("\(source.count) characters: \(String(describing: error))")
                continue
            }
        }
        let entity = "<!DOCTYPE styleSheet [<!ENTITY e \"2\">]>" + Self.good
        #expect(refusal(Self.edit, entity) == .splice(.read(.dtdForbidden)))
    }

    static let contradictions: [StyleSheetEdit] = [
        StyleSheetEdit(),
        StyleSheetEdit(sampleMoves: moves(1, move(2, 1))),
        // nothing, out of the list, twice, all of it
        StyleSheetEdit(names: cut(3)), StyleSheetEdit(names: cut(3, 3)),
        StyleSheetEdit(names: cut(3, 1, 1)), StyleSheetEdit(names: cut(3, 0, 1, 2)),
        // the sample of every format without a number
        StyleSheetEdit(samples: cut(3, 0), sampleMoves: moves(2, move(1, 0), move(2, 1))),
        // a sample behind the cut without a place, with a wrong one, before the cut, gone, past the list, twice
        StyleSheetEdit(samples: cut(3, 1)),
        StyleSheetEdit(samples: cut(3, 1), sampleMoves: moves(0)),
        StyleSheetEdit(samples: cut(4, 1), sampleMoves: moves(2, move(2, 1))),
        StyleSheetEdit(samples: cut(3, 1), sampleMoves: moves(2, move(2, 0))),
        StyleSheetEdit(samples: cut(3, 1), sampleMoves: moves(2, move(0, 1), move(2, 1))),
        StyleSheetEdit(samples: cut(3, 1), sampleMoves: moves(2, move(1, 0), move(2, 1))),
        StyleSheetEdit(samples: cut(3, 1), sampleMoves: moves(2, move(1, 2, merge: true), move(2, 1))),
        StyleSheetEdit(samples: cut(3, 1), sampleMoves: moves(2, move(2, 1, merge: true))),
        StyleSheetEdit(samples: cut(3, 1), sampleMoves: moves(2, move(2, 1), move(3, 2))),
        StyleSheetEdit(samples: cut(3, 1), sampleMoves: moves(2, move(2, 1), move(2, 1))),
        StyleSheetEdit(samples: cut(3, 1), sampleMoves: moves(-1, move(2, 1))),
    ]

    @Test(arguments: contradictions)
    func anEditThatContradictsItselfIsRefused(_ edit: StyleSheetEdit) {
        #expect(refusal(edit, Self.good) == .invalidEdit)
    }

    /// Neighbours that go are one patch; those that do not touch are as many as the limit allows.
    @Test func manyEntries() throws {
        let count = 20_000
        let names = #"<cellStyle xfId="0"/>"# + String(repeating: #"<cellStyle xfId="1"/>"#, count: count)
        let source = small(names: names)
        let edit = StyleSheetEdit(
            names: IndexedCut(total: count + 1, indices: (1...UInt32(count)).map(\.self)), samples: cut(2, 1))
        #expect(refusal(edit, Array(source.utf8), patchLimit: 2) == nil)
        #expect(refusal(edit, Array(source.utf8), patchLimit: 1) == .tooManyPatches)
        #expect(try apply(edit, to: source).text == small(samples: "<xf/>", names: #"<cellStyle xfId="0"/>"#))
    }

    // MARK: the fixtures

    /// What `apply_named` of `Tools/fixtures/style_reference.py` leaves: `xfId` of the formats, the names with theirs,
    /// `fontId` of the samples.
    static let fixtures: [(String, String)] = [
        ("neg_extension.xlsx", "0|Normal 0,Foo 1|0,1"), ("pos_basic.xlsx", "0,1|Normal 0,Foo 1|0,1"),
        ("pos_builtin_kept.xlsx", "0|Normal 0,Hyperlink 1|0,1"), ("pos_macro_book.xlsm", "0|Normal 0|0"),
        ("pos_renumber.xlsx", "0,1,2|Normal 0,Bar 1,Baz 2|0,2,3"), ("pos_shared_sample.xlsx", "0|Normal 0|0"),
        ("pos_table_by_name.xlsx", "0|Normal 0,Foo 1|0,1"),
    ]

    @Test(arguments: fixtures)
    func aFixtureIsAsTheReferenceLeavesIt(_ file: String, _ expected: String) async throws {
        let source = try await StyleFixture.styles(file)
        let result = try apply(try StyleFixture.edit(file, source), to: source).text
        #expect(StyleFixture.lists(result) == expected)
        for (before, after) in [("^", "<cellStyleXfs"), ("</cellStyles>", "$")] {
            let pattern = try Regex("(?s)\(before).*\(after)")
            #expect(source.firstMatch(of: pattern)?.0 == result.firstMatch(of: pattern)?.0)
        }
        for list in ["cellStyleXfs", "cellXfs", "cellStyles"] {
            let body = try #require(result.firstMatch(of: try Regex("(?s)<\(list) count=\"(\\d+)\">(.*)</\(list)>")))
            let entries = String(body.output[2].substring ?? "").components(separatedBy: "/>").count - 1
            #expect(body.output[1].substring.flatMap { Int($0) } == entries, "\(list)")
        }
    }
}

private func small(
    samples: String = "<xf/><xf/>", formats: String = "<xf/>", names: String, count: String? = nil
) -> String {
    let count = count.map { " count=\"\($0)\"" } ?? ""
    return "<styleSheet xmlns=\"\(main)\"><cellStyleXfs\(count)>\(samples)</cellStyleXfs><cellXfs>\(formats)</cellXfs>"
        + "<cellStyles\(count)>\(names)</cellStyles></styleSheet>"
}

/// The fixtures of the card of STYLE-003, all written by one generator: regular expressions are enough here.
enum StyleFixture {
    static let removed: [String: Set<String>] = [
        "neg_extension.xlsx": ["Bar"], "pos_basic.xlsx": ["Bar", "Baz"], "pos_builtin_kept.xlsx": ["Foo"],
        "pos_macro_book.xlsm": ["Foo", "Bar"], "pos_renumber.xlsx": ["Foo"],
        "pos_shared_sample.xlsx": ["Foo", "Foo2"], "pos_table_by_name.xlsx": ["Bar"],
    ]
    static let part = PartName(rawValue: "/xl/styles.xml")

    static func styles(_ file: String) async throws -> String {
        let found = await preflight(Fixtures.url("STYLE-003/\(file)"), limits: ReadLimits(), log: QuietLog())
        let stream = try #require(found.package as? ZipPackage).stream(part)
        var bytes: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = try chunk.withUnsafeMutableBytes { try stream.read(into: $0) }
            if count == 0 { return String(decoding: bytes, as: UTF8.self) }
            bytes += chunk[..<count]
        }
    }

    static func basis(_ file: String, _ styles: String) throws -> StyleBasis {
        let gone = try #require(removed[file])
        let samples = values("fontId", of: "xf", in: "cellStyleXfs", styles).count
        var uses = [UInt32](repeating: 0, count: samples)
        let formats = values("xfId", of: "xf", in: "cellXfs", styles)
        for number in formats { uses[try #require(Int(number))] += 1 }
        let names = zip(
            values("name", of: "cellStyle", in: "cellStyles", styles),
            values("xfId", of: "cellStyle", in: "cellStyles", styles))
        return StyleBasis(
            part: part, samples: samples, formats: formats.count, formatsBySample: uses,
            names: names.map { StyleName(sample: UInt32($0.1) ?? 0, isUnused: gone.contains($0.0)) })
    }

    static func edit(_ file: String, _ styles: String) throws -> StyleSheetEdit {
        let id = OpportunityID(rawValue: "STYLE-003")
        let selection = StyleSelection(basis: try basis(file, styles), unusedNames: id, equalNames: nil)
        let change = try #require(StyleResolver(selection)?.resolve().changes.first)
        guard case .editStyles(let edit) = change.action else { throw CocoaError(.featureUnsupported) }
        return edit
    }

    static func lists(_ styles: String) -> String {
        let names = zip(
            values("name", of: "cellStyle", in: "cellStyles", styles),
            values("xfId", of: "cellStyle", in: "cellStyles", styles))
        return [
            values("xfId", of: "xf", in: "cellXfs", styles).joined(separator: ","),
            names.map { "\($0.0) \($0.1)" }.joined(separator: ","),
            values("fontId", of: "xf", in: "cellStyleXfs", styles).joined(separator: ","),
        ].joined(separator: "|")
    }

    private static func values(_ attribute: String, of element: String, in list: String, _ styles: String) -> [String] {
        let body =
            styles.components(separatedBy: "<\(list) ").dropFirst().first?
            .components(separatedBy: "</\(list)>").first ?? ""
        return body.components(separatedBy: "<\(element) ").dropFirst().compactMap {
            $0.components(separatedBy: "\(attribute)=\"").dropFirst().first?.components(separatedBy: "\"").first
        }
    }
}
