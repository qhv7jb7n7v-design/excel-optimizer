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
private let office = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
private let relationships = "http://schemas.openxmlformats.org/package/2006/relationships"
private let revision = "http://schemas.microsoft.com/office/spreadsheetml/2014/revision"
private let guid = "{0A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D}"
private let bare = "0A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D"

private func graph(at url: URL, limits: ReadLimits = ReadLimits()) async throws -> StyleGraph {
    let gate = await preflight(url, limits: limits, log: SilentLog())
    let context = try #require(gate.context)
    let package = try #require(gate.package)
    return try await StyleGraph.load(from: package, context: context)
}

/// `Normal` on sample 0 (used by the only format) and `names` on samples 1, 2, …
private func styleSheet(
    _ names: [String] = ["Foo"], samples: String? = nil, styles: String? = nil, formats: String = "<xf xfId=\"0\"/>",
    root: String = "", after: String = ""
) -> String {
    let samples = samples ?? String(repeating: "<xf/>", count: names.count + 1)
    let styles =
        styles
        ?? "<cellStyle name=\"Normal\" xfId=\"0\" builtinId=\"0\"/>"
        + names.enumerated().map { "<cellStyle name=\"\($1)\" xfId=\"\($0 + 1)\"/>" }.joined()
    return "<styleSheet xmlns=\"\(main)\" \(root)><cellStyleXfs>\(samples)</cellStyleXfs>"
        + "<cellXfs>\(formats)</cellXfs><cellStyles>\(styles)</cellStyles>\(after)</styleSheet>"
}

private func named(_ name: String = "Foo", _ attributes: String = "xfId=\"1\"", _ children: String = "") -> String {
    "<cellStyle name=\"Normal\" xfId=\"0\" builtinId=\"0\"/><cellStyle name=\"\(name)\" \(attributes)>\(children)"
        + "</cellStyle>"
}

private func book(
    _ styles: String, sheet: String? = nil, extra: [PackagePart] = [], types: String = "",
    moreRelationships: String = ""
) -> [UInt8] {
    let sheet = sheet ?? "<worksheet xmlns=\"\(main)\"><sheetData/></worksheet>"
    var parts = smallWorkbook(sheet: sheet).filter { $0.name != "xl/_rels/workbook.xml.rels" }
    if !types.isEmpty, let index = parts.firstIndex(where: { $0.name == "[Content_Types].xml" }) {
        let text = String(decoding: parts[index].data, as: UTF8.self)
        parts[index].data = Array(text.replacingOccurrences(of: "</Types>", with: types + "</Types>").utf8)
    }
    parts.append(
        PackagePart(
            "xl/_rels/workbook.xml.rels",
            "<Relationships xmlns=\"\(relationships)\">"
                + "<Relationship Id=\"r1\" Type=\"\(office)/worksheet\" Target=\"worksheets/sheet1.xml\"/>"
                + "<Relationship Id=\"r2\" Type=\"\(office)/styles\" Target=\"styles.xml\"/>\(moreRelationships)</Relationships>"
        ))
    parts.append(PackagePart("xl/styles.xml", styles))
    return zip(parts + extra)
}

private func graph(
    _ styles: String, sheet: String? = nil, extra: [PackagePart] = [], types: String = "",
    moreRelationships: String = "", limits: ReadLimits = ReadLimits()
) async throws -> StyleGraph {
    let bytes = book(styles, sheet: sheet, extra: extra, types: types, moreRelationships: moreRelationships)
    return try await withFile(bytes, extension: "xlsx") {
        try await graph(at: $0, limits: limits)
    }
}

private func removed(_ graph: StyleGraph) -> [String] {
    graph.removed.map(\.name)
}

private func utf16(_ text: String) -> [UInt8] {
    [0xFF, 0xFE] + text.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
}

private func expected(_ card: String) throws -> [String: [String: Any]] {
    let data = try Data(contentsOf: Fixtures.url("\(card)/expected.json"))
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: [String: Any]])
}

@Suite struct StyleGraphFixtureTests {
    @Test func namedStyleFixtures() async throws {
        let cases = try expected("STYLE-003")
        #expect(cases.count == 38)
        for (file, want) in cases {
            let found = try await graph(at: Fixtures.url("STYLE-003/\(file)"))
            let comment = Comment(rawValue: file)
            #expect(found.refusal.map { [$0.rawValue] } ?? [] == want["blockers"] as? [String], comment)
            #expect(removed(found).sorted() == (want["removed"] as? [String])?.sorted(), comment)
            #expect(!found.removed.isEmpty == want["offered"] as? Bool, comment)
            if let samples = want["samplesAfter"] as? Int {
                #expect(found.scan.sampleCount - found.removedSamples.count == samples, comment)
            }
            if found.refusal == nil {
                let kept = zip(found.scan.styles, found.kept).compactMap { style, why in
                    why.map { [style.name, $0.rawValue] }
                }
                // the reference lists them by name
                #expect(kept.sorted { $0[0] < $1[0] } == want["kept"] as? [[String]], comment)
            }
        }
    }

    /// The named styles and the cell formats of the report A-04, as far as the graph counts them.
    @Test func analysisFixtures() async throws {
        for (file, want) in try expected("A-04") {
            let expect = try #require(want["expect"] as? [String: Any])
            let found = try await graph(at: Fixtures.url("A-04/\(file)"))
            let comment = Comment(rawValue: file)
            if let named = expect["named"] as? [String: Int] {
                let styles = found.scan.styles
                let builtin = styles.filter(\.isBuiltin).count
                let counts = [
                    "total": styles.count, "builtin": builtin, "custom": styles.count - builtin,
                    "unused": found.removed.count, "heldByTables": found.kept.filter { $0 == .referencedByTable }.count,
                ]
                // duplicates and merging need the contents of the samples: tasks S8 and S12
                for (name, value) in named where !["duplicateGroups", "duplicateExtra", "mergeable"].contains(name) {
                    #expect(counts[name] == value, "\(file) \(name)")
                }
            }
            if let total = (expect["cellXfs"] as? [String: Int])?["total"] {
                #expect(found.scan.formatSamples.count == total, comment)
            }
        }
    }
}

@Suite struct StyleGraphRefusalTests {
    @Test(arguments: [
        (styleSheet(styles: ""), StyleRefusal.noStyleSheet),
        (styleSheet(samples: ""), .noStyleSheet),
        (styleSheet(after: "<cellStyles/>"), .unexpectedMarkup),
        (styleSheet(samples: "<xf/><xf/><foo/>"), .unexpectedMarkup),
        (styleSheet(samples: "<xf/><xf xfId=\"0\"/>"), .unexpectedMarkup),
        (styleSheet(formats: "<cellStyle name=\"x\"/>"), .unexpectedMarkup),
        (styleSheet(after: "<dxfs><xf/></dxfs>"), .unexpectedMarkup),
        (styleSheet(styles: named("Foo", "xfId=\"1\"", "") + "<cellStyle xfId=\"1\"/>"), .unexpectedMarkup),
        (styleSheet(styles: "<cellStyle name=\"Foo\" xfId=\"1\"/>"), .unexpectedMarkup),  // no name would be left
        (styleSheet(formats: "<xf xfId=\"2\"/>"), .invalidReference),
        (styleSheet(styles: named("Foo", "xfId=\"2\"")), .invalidReference),
        ("<styleSheet xmlns=\"\(main)\"><cellStyles>", .unreadableTable),
    ])
    func refused(styles: String, expected: StyleRefusal) async throws {
        let found = try await graph(styles)
        #expect(found.refusal == expected)
        #expect(found.removed.isEmpty)
    }

    /// Only one to ten plain digits are a number the cut can rewrite.
    @Test(arguments: ["&#49;", " 1", "1 ", "+1", "00000000001", "", "-1", "1.0", "one"])
    func formsOfTheSampleNumber(text: String) async throws {
        let styles = try await graph(styleSheet(styles: named("Foo", "xfId=\"\(text)\"")))
        #expect(styles.refusal == .invalidReference)
        let formats = try await graph(styleSheet(formats: "<xf xfId=\"0\"/><xf xfId=\"\(text)\"/>"))
        #expect(formats.refusal == .invalidReference)
    }

    @Test func stylesInUTF16() async throws {
        let parts = [PackagePart("xl/other.xml", "<a/>")]
        var bytes = smallWorkbook()
        bytes[3] = PackagePart(
            "xl/_rels/workbook.xml.rels",
            "<Relationships xmlns=\"\(relationships)\">"
                + "<Relationship Id=\"r1\" Type=\"\(office)/worksheet\" Target=\"worksheets/sheet1.xml\"/>"
                + "<Relationship Id=\"r2\" Type=\"\(office)/styles\" Target=\"styles.xml\"/></Relationships>")
        bytes.append(PackagePart("xl/styles.xml", bytes: utf16(styleSheet())))
        let found = try await withFile(zip(bytes + parts), extension: "xlsx") { try await graph(at: $0) }
        #expect(found.refusal == .unsupportedEncoding)
    }

    /// Two relationships, even to one part: L2 would refuse the copy.
    @Test func relatedTwice() async throws {
        let more = "<Relationship Id=\"r9\" Type=\"\(office)/styles\" Target=\"styles.xml\"/>"
        #expect(try await graph(styleSheet(), moreRelationships: more).refusal == .unexpectedMarkup)
    }

    @Test func noStylesPart() async throws {
        let found = try await withFile(zip(smallWorkbook()), extension: "xlsx") { try await graph(at: $0) }
        #expect(found.refusal == .noStyleSheet)
    }
}

@Suite struct StyleGraphKeptTests {
    @Test func unusedStyleGoes() async throws {
        let found = try await graph(styleSheet(["Foo", "Bar"], formats: "<xf xfId=\"0\"/><xf xfId=\"2\"/>"))
        #expect(removed(found) == ["Foo"])
        #expect(found.formatsBySample == [1, 0, 1])
        #expect(found.removedSamples == [1])
    }

    @Test(arguments: [
        "xfId=\"1\" foo=\"1\"", "xfId=\"1\" xmlns:a=\"urn:a\" a:name=\"x\"",
    ])
    func unknownAttributeKeeps(attributes: String) async throws {
        let found = try await graph(styleSheet(styles: named("Foo", attributes) + "<cellStyle name=\"B\" xfId=\"1\"/>"))
        #expect(removed(found) == ["B"])
        #expect(found.kept[1] == .hasExtension)
    }

    @Test(arguments: ["<extLst/>", "text", "<x/>", "<?p x?>", "&#32;", "\u{A0}", "<![CDATA[ ]]>", "<!-- a --><?p x?>"])
    func contentKeeps(children: String) async throws {
        let found = try await graph(
            styleSheet(styles: named("Foo", "xfId=\"1\"", children) + "<cellStyle name=\"B\" xfId=\"1\"/>"))
        #expect(removed(found) == ["B"])
    }

    /// The sample goes with its name, so what nobody knows in it keeps the name (НФТ-3).
    @Test(arguments: [
        "<xf><extLst/></xf>", "<xf><x/></xf>", "<xf foo=\"1\"/>", "<xf xmlns:a=\"urn:a\" a:fontId=\"1\"/>",
        "<xf><alignment foo=\"1\"/></xf>", "<xf><protection><x/></protection></xf>", "<xf>text</xf>",
        "<xf><?p x?></xf>", "<xf><alignment/><?p x?></xf>", "<xf><alignment>&#32;</alignment></xf>",
    ])
    func extendedSampleKeeps(sample: String) async throws {
        let found = try await graph(styleSheet(["Foo", "Bar"], samples: "<xf/>\(sample)<xf/>"))
        #expect(removed(found) == ["Bar"])
        #expect(found.kept[1] == .hasExtension)
    }

    @Test func ordinarySampleGoes() async throws {
        let sample =
            "<xf numFmtId=\"1\" applyFont=\"1\" quotePrefix=\"1\">\n<!-- a - <b> --> <alignment wrapText=\"1\"/>"
            + "<protection locked=\"0\"/></xf>"
        #expect(try await removed(graph(styleSheet(samples: "<xf/>\(sample)"))) == ["Foo"])
    }

    private static func table(_ attribute: String) -> String {
        "<table xmlns=\"\(main)\" id=\"1\" name=\"T\" ref=\"A1:A2\" \(attribute)/>"
    }

    /// An attribute called after a style takes a name in any XML part, whatever the case; so does any other place that
    /// is not of Office.
    @Test(arguments: [
        ("xl/tables/table1.xml", "dataCellStyle=\"FOO\""),
        ("xl/strange/part.xml", "headerRowCellStyle=\"foo\""),
        ("xl/part.bin.xml", "xmlns:q=\"urn:q\" q:AnyCELLSTYLE=\"Foo\""),
        ("xl/pivotTables/pivotTable1.xml", "pivotTableStyle=\"foo\""),
        ("xl/pivotTables/pivotTable1.xml", "vacatedStyle = 'Foo'"),
        ("xl/pivotTables/pivotTable1.xml", "pageStyle=\"F&#111;o\""), ("xl/a.xml", "stylesOfRows=\"Foo\""),
        ("xl/a.xml", "xmlns:q=\"urn:q\" q:look=\"FOO\""),
    ])
    func nameInAPart(path: String, attribute: String) async throws {
        let styles = styleSheet(["Foo", "Bar"])
        let found = try await graph(styles, extra: [PackagePart(path, Self.table(attribute))])
        #expect(removed(found) == ["Bar"])
        #expect(found.kept[1] == .referencedByTable)
    }

    /// Markup that is not of Office, or of no namespace at all.
    @Test(arguments: [
        "<a look=\"Foo\"/>", "<a><b/>foo</a>", "<a xmlns=\"urn:q\"><b><![CDATA[Foo]]></b></a>",
        "<q:a xmlns:q=\"urn:q\" xmlns=\"\(main)\"><c name=\"Bar\"/><q:b q:c=\"_x0046_oo\"/></q:a>",
    ])
    func nameInForeignMarkup(text: String) async throws {
        for bytes in [Array(text.utf8), utf16(text)] {
            let part = PackagePart("customXml/item1.xml", bytes: bytes)
            #expect(removed(try await graph(styleSheet(["Foo", "Bar"]), extra: [part])) == ["Bar"], "\(text)")
        }
    }

    /// Other styles and other names of the schemas of Office, and longer texts.
    @Test(arguments: [
        "<a xmlns=\"\(main)\" style=\"Foo\" errorStyle=\"Foo\" name=\"Foo\" defaultTableStyle=\"Foo\">Foo</a>",
        "<a xmlns:q=\"urn:schemas-microsoft-com:vml\"><q:b name=\"Foo\" style=\"Foo\">Foo</q:b></a>",
        "<a look=\"Foo 2\">Foo<b/> and <b/>!Foo</a>".replacing("Foo<b/>", with: "Foo!<b/>"),
    ])
    func whatIsNoName(text: String) async throws {
        let part = PackagePart("customXml/item1.xml", text)
        #expect(removed(try await graph(styleSheet(), extra: [part])) == ["Foo"], "\(text)")
    }

    @Test func nameInAUTF16Part() async throws {
        let part = PackagePart("xl/strange/part.xml", bytes: utf16(Self.table("dataCellStyle=\"Foo\"")))
        let found = try await graph(styleSheet(["Foo", "Bar"]), extra: [part])
        #expect(removed(found) == ["Bar"])
    }

    @Test func nameInTheStylesPart() async throws {
        let styles = styleSheet(["Foo", "Bar"], after: "<extLst><a dataCellStyle=\"Foo\"/></extLst>")
        #expect(try await removed(graph(styles)) == ["Bar"])
    }

    /// Neither the place of a part nor its type says that it holds no name.
    @Test(
        arguments: [
            ("docProps/table1.xml", nil), ("customXml/table1.xml", nil), ("CUSTOMXML/t.xml", nil),
            ("xl/tables/table1.dat", "application/octet-stream"), ("xl/media/image1.png", "image/png"),
            ("xl/a.bin", "application/vnd.ms-office.activeX"),
        ] as [(String, String?)])
    func nameWhereNobodyExpectsIt(path: String, type: String?) async throws {
        let types = type.map { "<Override PartName=\"/\(path)\" ContentType=\"\($0)\"/>" } ?? ""
        let text = Self.table("dataCellStyle=\"Foo\"")
        for bytes in [
            Array(text.utf8), Array((" \n" + text).utf8), utf16(text), [0xEF, 0xBB, 0xBF] + Array(text.utf8),
        ] {
            let part = PackagePart(path, bytes: bytes)
            let found = try await graph(styleSheet(["Foo", "Bar"]), extra: [part], types: types)
            #expect(removed(found) == ["Bar"])
        }
    }

    /// The word alone holds nothing: in the text of an element, in what is no XML, in a picture.
    @Test(
        arguments: [
            ("customXml/item1.xml", "<a>dataCellStyle=\"Foo\"</a>", nil),
            ("xl/a.bin", "\u{1}dataCellStyle=\"Foo\"", "application/octet-stream"),
            ("xl/media/image1.png", "\u{1}dataCellStyle=\"Foo\"", "image/png"),
        ] as [(String, String, String?)])
    func theWordAlone(path: String, text: String, type: String?) async throws {
        let types = type.map { "<Override PartName=\"/\(path)\" ContentType=\"\($0)\"/>" } ?? ""
        let found = try await graph(styleSheet(), extra: [PackagePart(path, text)], types: types)
        #expect(removed(found) == ["Foo"])
    }

    /// It may hold a name, and nobody can read it.
    @Test(arguments: [
        "<a dataCellStyle=\"x\"", "<?xml version=\"1.0\" encoding=\"UTF-7\"?><a/>",
        "<?xml version=\"1.0\" encoding=\"windows-1251\"?><a/>",
    ])
    func unreadableMarkupUnderAnotherType(text: String) async throws {
        let types = "<Override PartName=\"/xl/t.dat\" ContentType=\"application/octet-stream\"/>"
        let found = try await graph(styleSheet(), extra: [PackagePart("xl/t.dat", text)], types: types)
        #expect(found.refusal == .unreadableTable)
    }

    /// `_xHHHH_` is another spelling of a character.
    @Test(arguments: [
        ("_x0042_x", "Bx"), ("Bx", "_x0042_x"), ("B_X0078_", "bx"), ("_xD83D__xDE00_", "😀"),
        ("_x005F_x0042_x", "_x0042_x"), ("Stra_x00DF_e", "STRASSE"),
    ])
    func escapedName(name: String, mention: String) async throws {
        let part = PackagePart("xl/a.xml", Self.table("dataCellStyle=\"\(mention)\""))
        let found = try await graph(styleSheet([name, "Bar"]), extra: [part])
        #expect(removed(found) == ["Bar"])
        #expect(StyleNameForms.of("_x004_ _x00G1_ _x0042") == ["_x004_ _x00g1_ _x0042"])
    }

    /// Lower case alone does not make these one name.
    @Test(arguments: [
        ("Stra\u{DF}e", "STRASSE"), ("strasse", "STRA\u{1E9E}E"), ("\u{3A3}\u{391}\u{3A3}", "\u{3C3}\u{3B1}\u{3C2}"),
        ("\u{3C3}\u{3B1}\u{3C3}", "\u{3C3}\u{3B1}\u{3C2}"), ("\u{130}x", "ix"), ("Caf\u{E9}", "CAFE\u{301}"),
    ])
    func namesInOtherLetters(name: String, other: String) async throws {
        for (name, other) in [(name, other), (other, name)] {
            let part = PackagePart("xl/a.xml", Self.table("dataCellStyle=\"\(other)\""))
            #expect(removed(try await graph(styleSheet([name, "Bar"]), extra: [part])) == ["Bar"], "\(name)")
            // both in the list: which of them a table means is not known
            let twice = try await graph(styleSheet([name, other, "Bar"], formats: "<xf xfId=\"0\"/><xf xfId=\"1\"/>"))
            #expect(removed(twice) == ["Bar"], "\(name)")
            #expect(twice.twins[1] == nil && twice.twins[2] == nil, "\(name)")
        }
    }

    /// Which of several styles of one name Excel takes is not known.
    @Test(arguments: ["Foo", "FOO", "F_x006F_o"])
    func repeatedNameKeeps(twin: String) async throws {
        let found = try await graph(
            styleSheet(["Foo", twin, "Bar"], formats: "<xf xfId=\"0\"/><xf xfId=\"1\"/>"))
        #expect(removed(found) == ["Bar"])
        #expect(found.kept[2] == .repeatedName)
    }

    /// Without `builtinId="0"` any style may be Normal, whatever its name is in the language of the book.
    @Test func normalNobodyNames() async throws {
        for normal in ["", " builtinId=\"3\"", " builtinId=\"\""] {
            let styles = "<cellStyle name=\"Обычный\" xfId=\"2\"\(normal)/><cellStyle name=\"B\" xfId=\"1\"/>"
            let found = try await graph(styleSheet(samples: "<xf/><xf/><xf/>", styles: styles))
            #expect(found.refusal == .unexpectedMarkup)
        }
        // nothing would go: there is nothing to refuse
        let used = "<cellStyle name=\"Обычный\" xfId=\"0\"/><cellStyle name=\"B\" xfId=\"1\"/>"
        let found = try await graph(styleSheet(styles: used, formats: "<xf xfId=\"1\"/>"))
        #expect(found.refusal == nil && found.removed.isEmpty)
    }

    @Test func nameInASheet() async throws {
        let sheet =
            "<worksheet xmlns=\"\(main)\"><sheetData/><extLst><a dataCellStyle=\"Foo\"/></extLst></worksheet>"
        #expect(try await removed(graph(styleSheet(["Foo", "Bar"]), sheet: sheet)) == ["Bar"])
    }

    /// The word in the text of a cell takes no name.
    @Test func wordInACell() async throws {
        let sheet =
            "<worksheet xmlns=\"\(main)\"><sheetData><row r=\"1\"><c r=\"A1\" t=\"inlineStr\"><is>"
            + "<t>dataCellStyle=\"Foo\" CellStyle</t></is></c></row></sheetData></worksheet>"
        #expect(try await removed(graph(styleSheet(), sheet: sheet)) == ["Foo"])
    }

    @Test func brokenPartThatMayHoldAName() async throws {
        let styles = styleSheet()
        let broken = [
            PackagePart("xl/tables/table1.xml", "<table"),
            PackagePart("xl/strange.xml", "<a dataCellStyle=\"x\""),
        ]
        for part in broken {
            #expect(try await graph(styles, extra: [part]).refusal == .unreadableTable)
        }
    }

    // MARK: xr:uid

    private static func uid(_ attributes: String, _ space: String = revision) -> String {
        styleSheet(styles: named("Foo", "xfId=\"1\" \(attributes)"), root: "xmlns:xr=\"\(space)\"")
    }

    @Test func uidAloneProtectsNothing() async throws {
        #expect(try await removed(graph(Self.uid("xr:uid=\"\(guid)\""))) == ["Foo"])
        let other = styleSheet(styles: named("Foo", "xfId=\"1\" xmlns:r9=\"\(revision)\" r9:uid=\"\(guid)\""))
        #expect(try await removed(graph(other)) == ["Foo"])
    }

    @Test func uidOfAnotherNamespaceOrForm() async throws {
        for styles in [
            Self.uid("xr:uid=\"\(guid)\"", "urn:other"), Self.uid("xr:uid=\"\(bare)\""),
            Self.uid("xr:uid=\"{x}\""),
        ] {
            let found = try await graph(styles)
            #expect(found.removed.isEmpty)
        }
    }

    @Test(arguments: [
        ("xl/strange.xml", "<a b=\"\(guid)\"/>", false),
        ("docProps/custom.xml", "<a>\(bare.lowercased())</a>", false),
        ("customXml/item1.xml", "<a>\(bare)</a>", false),
        ("xl/thing.bin", "junk\(bare)junk", false),
        ("xl/_rels/drawing1.xml.rels", "<a Id=\"\(bare)\"/>", false),
        ("xl/thing.bin", bare, true),
    ])
    func uidMentionedElsewhere(path: String, text: String, isUTF16: Bool) async throws {
        let part = PackagePart(path, bytes: isUTF16 ? utf16(text) : Array(text.utf8))
        let found = try await graph(Self.uid("xr:uid=\"\(guid)\""), extra: [part])
        #expect(found.kept == [.builtin, .hasExtension])
        #expect(found.refusal == nil)
    }

    @Test func uidInASheet() async throws {
        let sheet = "<worksheet xmlns=\"\(main)\"><sheetData/><extLst><a b=\"\(bare)\"/></extLst></worksheet>"
        let found = try await graph(Self.uid("xr:uid=\"\(guid)\""), sheet: sheet)
        #expect(found.kept == [.builtin, .hasExtension])
    }

    /// If it is one by its bytes: the type alone says nothing.
    @Test(arguments: [true, false])
    func uidInAnImageIsNotLookedFor(isPicture: Bool) async throws {
        let head: [UInt8] = isPicture ? [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] : [1]
        let part = PackagePart("xl/media/image1.png", bytes: head + Array(bare.utf8))
        let types = smallWorkbook()[0]
        let typed = String(decoding: types.data, as: UTF8.self)
            .replacingOccurrences(
                of: "</Types>", with: "<Default Extension=\"png\" ContentType=\"image/png\"/></Types>")
        var parts = smallWorkbook().filter {
            $0.name != "[Content_Types].xml" && !$0.name.hasSuffix("workbook.xml.rels")
        }
        parts.append(PackagePart("[Content_Types].xml", typed))
        parts.append(
            PackagePart(
                "xl/_rels/workbook.xml.rels",
                "<Relationships xmlns=\"\(relationships)\">"
                    + "<Relationship Id=\"r1\" Type=\"\(office)/worksheet\" Target=\"worksheets/sheet1.xml\"/>"
                    + "<Relationship Id=\"r2\" Type=\"\(office)/styles\" Target=\"styles.xml\"/></Relationships>"))
        parts.append(PackagePart("xl/styles.xml", Self.uid("xr:uid=\"\(guid)\"")))
        parts.append(part)
        let found = try await withFile(zip(parts), extension: "xlsx") { try await graph(at: $0) }
        #expect(removed(found) == (isPicture ? ["Foo"] : []))
    }

    @Test func uidTwice() async throws {
        let attributes = "xfId=\"1\" xr:uid=\"\(guid)\""
        let styles = styleSheet(
            styles: named("Foo", attributes)
                + "<cellStyle name=\"B\" \(attributes)/><cellStyle name=\"C\" xfId=\"1\"/>",
            root: "xmlns:xr=\"\(revision)\"")
        #expect(try await removed(graph(styles)) == ["C"])
    }
}

/// Longer than the first bytes that are kept of a part.
private let longHead = "<?xml version=\"1.0\"?><!-- " + String(repeating: "long ", count: 2_000) + "-->"

@Suite struct StyleRootFinderTests {
    @Test(arguments: [
        ("<macrosheet>", true), ("<macrosheet a=\"1\">", true), ("<macrosheet/>", true), ("<x:macrosheet\n>", true),
        ("<?xml version=\"1.0\"?>\n<!-- a - b -> c --><?p <q ?><macrosheet>", true),
        ("<!---> <a> --><macrosheet>", true), ("<!-- <macrosheet> --><a>", false), ("<?p <macrosheet> ?><a>", false),
        ("<macrosheets>", false), ("<macroshee>", false), ("<macrosheet:a>", false), ("<Macrosheet>", false),
        ("<a><macrosheet>", false), ("<!DOCTYPE a><macrosheet>", false), ("macrosheet", false), ("<macrosheet", false),
    ])
    func theRoot(text: String, isMacroSheet: Bool) {
        for bytes in [Array(text.utf8), utf16(text)] {
            for step in [1, 3, 1_000] {
                var finder = StyleRootFinder()
                var rest = bytes[...]
                while !rest.isEmpty {
                    finder.feed(rest.prefix(step))
                    rest = rest.dropFirst(step)
                }
                #expect(finder.isMacroSheet == isMacroSheet, "\(text) \(step)")
            }
        }
    }
}

@Suite struct StyleMentionScannerTests {
    /// A call is found wherever a piece ends, with blanks before the bracket and in either case.
    @Test(arguments: [1, 2, 7, 24, 25, 35, 64, 1_000])
    func aCallAcrossPieces(step: Int) {
        for (text, isCall) in [
            ("GET.CELL(", true), ("evaluate   (", true), ("Evaluate\u{20}\n(", true), ("GETCELL(", false),
            ("VALUATE(", false), ("EVALUATE)(", false), ("get.cell", false), ("(evaluate", false),
        ] {
            for lead in 0...3 {
                let whole = String(repeating: "(", count: lead) + "abcdefgh" + text + " tail"
                for bytes in [Array(whole.utf8), utf16(whole)] {
                    #expect(Self.hits(bytes, step: step).mayAskStyleName == isCall, "\(text) \(lead)")
                }
            }
        }
    }

    /// What the bytes do not show is suspected wherever a piece ends; what every book has is not.
    @Test(arguments: [1, 2, 7, 24, 35, 64, 1_000])
    func aHiddenCall(step: Int) {
        for (text, isSuspected) in [
            ("EVALUATE&#40;", true), ("EV&#65;LUATE(", true), ("get&#x2E;cell(", true), ("&#x0000000000000045;V", true),
            ("evaluate&#10;(", true), ("evaluate \n&#x20;", true), ("EVAL<!-- x -->UATE(", true),
            ("EVALUATE<![CDATA[(]]>", true), ("EVALUATE<?x y?>(", true), ("<?xmlx?>", true),
            ("<?xml version=\"1.0\"?>", false), ("a&#10;(b&#xD;)", false), ("Sheet1!A1?&amp;&#8230;&#1040;", false),
        ] {
            for lead in [0, 1, 8, 33, 40] {
                let whole = String(repeating: "-", count: lead) + text + "<a/>"
                for bytes in [Array(whole.utf8), utf16(whole)] {
                    #expect(Self.hits(bytes, step: step).mayAskStyleName == isSuspected, "\(text) \(lead)")
                }
            }
        }
    }

    /// A zero that is no half of a sign in UTF-16 is damage, and L2 sees it.
    @Test(arguments: [1, 2, 7, 1_000])
    func aZeroOutOfPlace(step: Int) throws {
        let whole = "<?xml version=\"1.0\"?><a/>"
        for bytes in [Array(whole.utf8), utf16(whole)] {
            #expect(!Self.hits(bytes, step: step).mayAskStyleName)
            let unit = bytes.count / whole.utf8.count
            var damaged = bytes
            damaged.insert(0, at: 3 * unit)
            var search = L2StyleSearch(ids: [])
            try search.read(MemoryByteSource(damaged))
            #expect(search.mayAskStyleName && Self.hits(damaged, step: step).mayAskStyleName, "\(unit)")
        }
    }

    /// However many blanks stand before the bracket, and in a time that does not depend on their number but in proportion.
    @Test(arguments: [1, 7, 35, 36, 64, 1_000, 1 << 20])
    func anyNumberOfBlanks(step: Int) {
        for count in [16, 17, 34, 35, 36, 5_000] {
            let blanks = String(repeating: " \n\t ", count: count / 4 + 1).prefix(count)
            for (word, isCall) in [("GET.CELL", true), ("evaluate", true), ("xGETCELL", false), ("evaluate)", false)] {
                let text = "<f>" + word + blanks + "(40,A1)</f>"
                for bytes in [Array(text.utf8), utf16(text)] {
                    #expect(Self.hits(bytes, step: step).mayAskStyleName == isCall, "\(word) \(count)")
                }
            }
        }
    }

    private static func hits(_ bytes: [UInt8], step: Int) -> StyleMentionHits {
        var scanner = StyleMentionScanner(StyleSearch(guids: [StyleGUID(Array(bare.utf8))].compactMap { $0 }))
        var start = 0
        while start < bytes.count {
            let end = min(start + step, bytes.count)
            bytes[start..<end].withUnsafeBytes { scanner.feed($0) }
            start = end
        }
        return scanner.hits
    }

    /// A match across pieces is found, and counted once.
    @Test(arguments: [1, 2, 7, 8, 9, 35, 36, 37, 64, 1000])
    func acrossPieces(step: Int) {
        let text = "<a dataCellStyle=\"x\" u=\"{\(bare)}\"/> -5 --- \(bare.lowercased())"
        let filler = String(repeating: "x-", count: 40)
        for bytes in [Array((filler + text + filler).utf8), utf16(filler + text)] {
            let hits = Self.hits(bytes, step: step)
            #expect(hits.mayNameStyle)
            #expect(hits.guids == [0: 2])
        }
    }

    @Test func nothingToSee() {
        let hits = Self.hits(Array("<c s=\"1\"><v>cell style 1-2-3</v></c>".utf8), step: 5)
        #expect(hits == StyleMentionHits())
    }

    /// The bytes tell the attributes and namespaces every book has from the others wherever a piece ends.
    @Test(arguments: [1, 2, 7, 35, 36, 64, 1_000])
    func placesAcrossPieces(step: Int) {
        let office = "xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\""
        for (text, mayName) in [
            ("<a \(office)>", false), ("<a xmlns:xr = 'http://schemas.microsoft.com/office/x/2014/revision'>", false),
            ("<col style=\"5\" min=\"1\"/>", false), ("<b errorStyle='stop'/><c:style val=\"2\"/>", false),
            ("<t>my style = 5</t>", false), ("<tableStyleInfo name=\"x\"/><v>styles</v>", false),
            ("<b pageStyle=\"x\"/>", true), ("<b STYLE=\"x\"/>", true), ("<b q:styleName \n= \"x\"/>", true),
            ("<b xmlns:q=\"urn:q\"/>", true), ("<b xmlns=\"\"/>", true), ("<b xmlns=\"http://schemas.open\"/>", true),
        ] {
            for lead in [0, 1, 8, 33, 40] {
                let whole = String(repeating: "- ", count: lead) + text + "<a/>"
                #expect(Self.hits(Array(whole.utf8), step: step).mayNameStyle == mayName, "\(text) \(lead)")
                #expect(Self.hits(utf16(whole), step: step).mayNameStyle)
            }
        }
    }
}

@Suite struct StyleGraphBasisTests {
    /// A format without `xfId` is on sample 0 and is not one of the written numbers.
    @Test func basisCountsWrittenNumbers() async throws {
        let styles = styleSheet(["Foo", "Bar"], formats: "<xf/><xf xfId=\"0\"/><xf xfId=\"2\"/>")
        let basis = try #require(try await graph(styles).basis)
        #expect(basis.part == PartName(rawValue: "/xl/styles.xml"))
        #expect(basis.samples == 3)
        #expect(basis.formats == 3)
        #expect(basis.formatsBySample == [1, 0, 1])
        #expect(basis.names.map(\.sample) == [0, 1, 2])
        #expect(basis.names.map(\.isUnused) == [false, true, false])
    }

    @Test func noBasisWhenRefused() async throws {
        #expect(try await graph(styleSheet(formats: "<xf xfId=\"9\"/>")).basis == nil)
    }
}

/// Names in the text of macros (STYLE-003, 4). The projects are those of the fixtures.
@Suite struct StyleGraphMacroTests {
    private static let vba = PartName(rawValue: "/xl/vbaProject.bin")

    /// It says `Old look` in a comment.
    private static func project() async throws -> [UInt8] {
        let gate = await preflight(
            Fixtures.url("STYLE-003/neg_macro_comment.xlsm"), limits: ReadLimits(), log: SilentLog())
        return try #require(gate.package).stream(vba).readAll(maxBytes: 1 << 20)
    }

    /// Whatever the package calls the part: L2 does not ask it either.
    @Test(arguments: [
        ("xl/vbaProject.bin", ""), ("customXml/a.dat", "text/plain"), ("xl/media/image1.png", "image/png"),
        ("xl/strange.xml", "application/xml"),
    ])
    func aProjectAnywhere(path: String, type: String) async throws {
        let types = type.isEmpty ? "" : "<Override PartName=\"/\(path)\" ContentType=\"\(type)\"/>"
        let part = PackagePart(path, bytes: try await Self.project())
        let found = try await graph(styleSheet(["Old look", "Foo"]), extra: [part], types: types)
        if found.refusal == nil {
            #expect(removed(found) == ["Foo"])
            #expect(found.kept[1] == .referencedByMacro)
        } else {
            #expect(path.hasSuffix(".xml") && found.refusal == .unreadableTable)
        }
    }

    @Test(arguments: [
        (
            "xl/macrosheets/sheet1.xml",
            "<macrosheet xmlns=\"\(main)\"><f>APPLY.STYLE(&quot;FOO&quot;)</f></macrosheet>", true
        ),
        ("xl/odd.xml", "<x:macrosheet xmlns:x=\"urn:x\"><v>Fo<!-- -->o</v></x:macrosheet>", true),
        (
            "xl/odd.xml",
            "<macrosheet xmlns:mc=\"http://schemas.openxmlformats.org/markup-compatibility/2006\">"
                + "<mc:AlternateContent><mc:Choice Requires=\"a\"><f>Foo</f></mc:Choice></mc:AlternateContent></macrosheet>",
            true
        ),
        ("xl/macrosheets/a.xml", "<a>Foo</a>", true),
        ("xl/odd.xml", "<macrom:macrosheet xmlns:macrom=\"urn:x\"><f>Foo</f></macrom:macrosheet>", true),
        ("xl/odd.xml", "<macroshee xmlns=\"\(main)\"><f>Foo</f></macroshee>", false),
        ("xl/odd.xml", "<macrosheet xmlns=\"\(main)\"><f>Fo</f><f>o</f></macrosheet>", false),
        ("xl/odd.xml", "<sheet xmlns=\"\(main)\"><f>Foo</f></sheet>", false),
        ("xl/odd.xml", "\(longHead)<macrosheet xmlns=\"\(main)\"><f>Foo</f></macrosheet>", true),
        ("xl/odd.xml", "\(longHead)<sheet xmlns=\"\(main)\" a=\"macrosheet\"><f>Foo</f></sheet>", false),
    ])
    func aMacroSheet(path: String, text: String, isHeld: Bool) async throws {
        for bytes in [Array(text.utf8), utf16(text)] {
            let found = try await graph(styleSheet(["Foo", "Bar"]), extra: [PackagePart(path, bytes: bytes)])
            #expect(removed(found) == (isHeld ? ["Bar"] : ["Foo", "Bar"]))
        }
    }

    /// Only by its relationship: the root is another one and the word stands nowhere.
    @Test func aMacroSheetByItsRelationship() async throws {
        let more =
            "<Relationship Id=\"r9\" Type=\"http://schemas.microsoft.com/office/2006/relationships/xlMacrosheet\" "
            + "Target=\"odd.xml\"/>"
        let found = try await graph(
            styleSheet(["Foo"]), extra: [PackagePart("xl/odd.xml", "<a>Foo</a>")], moreRelationships: more)
        #expect(removed(found) == [])
    }

    @Test func aMacroSheetByItsType() async throws {
        let type = "<Override PartName=\"/xl/odd.xml\" ContentType=\"application/vnd.ms-excel.intlmacrosheet+xml\"/>"
        let found = try await graph(
            styleSheet(["Foo"]), extra: [PackagePart("xl/odd.xml", "<a>Foo</a>")], types: type)
        #expect(removed(found) == [])
    }

    /// The part of a sheet that is a macro sheet by its root.
    @Test func aWorksheetThatIsAMacroSheet() async throws {
        let found = try await graph(
            styleSheet(["Foo"]), sheet: "<macrosheet xmlns=\"\(main)\"><f>Foo</f></macrosheet>")
        #expect(removed(found) == [])
    }

    /// The same of the places a name may stand in. The rule is written twice, so that one slip does not blind both.
    @Test func bothKnowTheSamePlaces() async throws {
        #expect(Set(L2StyleWord.others) == StyleNamePlace.otherStyles)
        #expect(Set(L2StyleWord.office) == Set(StyleNamePlace.officeNamespaces))
        var random = SystemRandomNumberGenerator()
        let pieces = [
            "<b ", "style", "Style", "STYLE", "error", "page", "=", " = ", "\"x\"", "'x'", " ", "/>",
            "<c:style val=\"1\"",
            "xmlns", "xmlns:q", "\"urn:q\"", "\"\(main)\"", "'http://www.w3.org/2000/svg'", "\"http://www.w3.or\"", ":",
            "defaultPivot",
            ">", "\n", ".", "-", "б", "\"", "col style=\"5\"", "s",
        ]
        var hits = 0
        for _ in 0..<20_000 {
            let text = (0..<Int.random(in: 1...9, using: &random)).map { _ in pieces.randomElement(using: &random) ?? ""
            }
            .joined()
            let bytes = Array("<a>\(text) </a>".utf8)
            var scanner = StyleMentionScanner(StyleSearch(guids: []))
            bytes.withUnsafeBytes { scanner.feed($0) }
            var search = L2StyleSearch(ids: [])
            try search.read(MemoryByteSource(bytes))
            #expect(scanner.hits.mayNameStyle == search.mayNameStyle, "\(text)")
            #expect(search.mayNameStyle || scanner.declaresNamespace == search.declaresNamespace, "\(text)")
            hits += search.mayNameStyle ? 1 : 0
        }
        #expect(hits > 500 && hits < 18_000, "\(hits)")
    }

    /// Whether a part may ask for the name of a style: what L2 doubts the module has to doubt too, also in a part
    /// with damaged bytes, or L2 refuses the whole copy for a merge the module has offered.
    @Test func l2DoubtsNoPartTheModuleTrusts() throws {
        var random = SystemRandomNumberGenerator()
        let pieces = [
            "<", "!", "?", "&", "#", "65;", "x41;", "0", "(", "GET.CELL", "evaluate", " ", "xml ", "\0", "a", "\u{1}",
            "б", "]]>",
        ].map { Array($0.utf8) }
        var hits = 0
        for _ in 0..<20_000 {
            let bytes =
                Array("<a>".utf8)
                + (0..<Int.random(in: 1...8, using: &random))
                .flatMap { _ in pieces.randomElement(using: &random) ?? [] } + Array(" </a>".utf8)
            var scanner = StyleMentionScanner(StyleSearch(guids: []))
            let cut = Int.random(in: 0...bytes.count, using: &random)
            for piece in [bytes[..<cut], bytes[cut...]] { Array(piece).withUnsafeBytes { scanner.feed($0) } }
            var search = L2StyleSearch(ids: [])
            try search.read(MemoryByteSource(bytes))
            #expect(!search.mayAskStyleName || scanner.hits.mayAskStyleName, "\(bytes)")
            hits += search.mayAskStyleName ? 1 : 0
        }
        #expect(hits > 500 && hits < 18_000, "\(hits)")
    }

    /// The module and L2 look in two ways, and L2 may never find more: it would refuse what the module offered.
    @Test func bothSearchesFindTheSame() throws {
        var random = SystemRandomNumberGenerator()
        let letters = ["a", "B", "б", "Ё", "ß", "SS", "İ", "i", "Σ", "ς", "é", "e\u{301}", " ", "\"", "_x0042_", "2"]
        func text(_ length: ClosedRange<Int>) -> String {
            (0..<Int.random(in: length, using: &random)).map { _ in letters.randomElement(using: &random) ?? "" }
                .joined()
        }
        var hits = 0
        for _ in 0..<3_000 {
            let names = (0..<4).map { _ in text(1...4) }
            let body = text(0...40)
            let folded = NameKey.ofBinary(body)
            var any = false
            for name in names {
                let keys = StyleNameForms.of(name).flatMap { [$0, $0.replacing("\"", with: "\"\"")] }
                var search = SubstringSearch(keys.map { String(decoding: NameKey.of($0), as: UTF8.self) })
                let isSearched = search.look(in: folded)
                #expect(isSearched)
                let isFound = search.found.contains(true)
                #expect(
                    try L2StyleMacros(L2StyleText(name).spellings).areSaid(in: body) == isFound, "\(name) | \(body)")
                any = any || isFound
            }
            #expect(try L2StyleMacros(names.flatMap { L2StyleText($0).spellings }).areSaid(in: body) == any)
            hits += any ? 1 : 0
        }
        #expect(hits > 300 && hits < 2_900)
    }
}
