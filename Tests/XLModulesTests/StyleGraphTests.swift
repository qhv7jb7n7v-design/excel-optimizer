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

private func book(_ styles: String, sheet: String? = nil, extra: [PackagePart] = []) -> [UInt8] {
    let sheet = sheet ?? "<worksheet xmlns=\"\(main)\"><sheetData/></worksheet>"
    var parts = smallWorkbook(sheet: sheet).filter { $0.name != "xl/_rels/workbook.xml.rels" }
    parts.append(
        PackagePart(
            "xl/_rels/workbook.xml.rels",
            "<Relationships xmlns=\"\(relationships)\">"
                + "<Relationship Id=\"r1\" Type=\"\(office)/worksheet\" Target=\"worksheets/sheet1.xml\"/>"
                + "<Relationship Id=\"r2\" Type=\"\(office)/styles\" Target=\"styles.xml\"/></Relationships>"))
    parts.append(PackagePart("xl/styles.xml", styles))
    return zip(parts + extra)
}

private func graph(
    _ styles: String, sheet: String? = nil, extra: [PackagePart] = [], limits: ReadLimits = ReadLimits()
) async throws -> StyleGraph {
    try await withFile(book(styles, sheet: sheet, extra: extra), extension: "xlsx") {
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
        #expect(cases.count == 20)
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

    @Test(arguments: ["<extLst/>", "text", "<x/>"])
    func contentKeeps(children: String) async throws {
        let found = try await graph(
            styleSheet(styles: named("Foo", "xfId=\"1\"", children) + "<cellStyle name=\"B\" xfId=\"1\"/>"))
        #expect(removed(found) == ["B"])
    }

    /// The sample goes with its name, so what nobody knows in it keeps the name (НФТ-3).
    @Test(arguments: [
        "<xf><extLst/></xf>", "<xf><x/></xf>", "<xf foo=\"1\"/>", "<xf xmlns:a=\"urn:a\" a:fontId=\"1\"/>",
        "<xf><alignment foo=\"1\"/></xf>", "<xf><protection><x/></protection></xf>", "<xf>text</xf>",
    ])
    func extendedSampleKeeps(sample: String) async throws {
        let found = try await graph(styleSheet(["Foo", "Bar"], samples: "<xf/>\(sample)<xf/>"))
        #expect(removed(found) == ["Bar"])
        #expect(found.kept[1] == .hasExtension)
    }

    @Test func ordinarySampleGoes() async throws {
        let sample =
            "<xf numFmtId=\"1\" applyFont=\"1\" quotePrefix=\"1\">\n <alignment wrapText=\"1\"/>"
            + "<protection locked=\"0\"/></xf>"
        #expect(try await removed(graph(styleSheet(samples: "<xf/>\(sample)"))) == ["Foo"])
    }

    private static func table(_ attribute: String) -> String {
        "<table xmlns=\"\(main)\" id=\"1\" name=\"T\" ref=\"A1:A2\" \(attribute)/>"
    }

    /// Any `*CellStyle` in any XML part takes a name, whatever the case.
    @Test(arguments: [
        ("xl/tables/table1.xml", "dataCellStyle=\"FOO\""),
        ("xl/strange/part.xml", "headerRowCellStyle=\"foo\""),
        ("xl/part.bin.xml", "xmlns:q=\"urn:q\" q:AnyCELLSTYLE=\"Foo\""),
    ])
    func nameInAPart(path: String, attribute: String) async throws {
        let styles = styleSheet(["Foo", "Bar"])
        let found = try await graph(styles, extra: [PackagePart(path, Self.table(attribute))])
        #expect(removed(found) == ["Bar"])
        #expect(found.kept[1] == .referencedByTable)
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

    /// Properties and `customXml` are data of their own.
    @Test(arguments: ["docProps/custom.xml", "customXml/item1.xml"])
    func otherPeoplesData(path: String) async throws {
        let found = try await graph(styleSheet(), extra: [PackagePart(path, Self.table("dataCellStyle=\"Foo\""))])
        #expect(removed(found) == ["Foo"])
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

    @Test func uidInAnImageIsNotLookedFor() async throws {
        let part = PackagePart("xl/media/image1.png", bare)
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
        #expect(removed(found) == ["Foo"])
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

@Suite struct StyleMentionScannerTests {
    private static func hits(_ bytes: [UInt8], step: Int) -> StyleMentionHits {
        var scanner = StyleMentionScanner(StyleSearch(guids: [bare.lowercased()]))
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
