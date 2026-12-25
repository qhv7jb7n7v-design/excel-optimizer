import Foundation
import Testing

@testable import XLCore
@testable import XLPackage

// L2 of cell styles (design 5.2, sections 4.4 and 15). The copies are made here, by a cutter that knows nothing of the
// one the program writes with: what L2 proves must not depend on how a copy was made.

private let schemas = "http://schemas.openxmlformats.org/"
private let sheetML = "\(schemas)spreadsheetml/2006/main"
private let relations = "\(schemas)officeDocument/2006/relationships"
private let revision = "http://schemas.microsoft.com/office/spreadsheetml/2014/revision"
private let stylesPart = PartName(rawValue: "/xl/styles.xml")

private func guid(_ number: Int) -> String {
    let tail = String(number, radix: 16, uppercase: true)
    return "0A1B2C3D-00FE-4000-8000-" + String(repeating: "0", count: 12 - tail.count) + tail
}

// MARK: - a style sheet

/// `xl/styles.xml` as lists of elements. An element that went leaves the line break behind it, as a cut does.
struct StyleSheetText: Sendable {
    struct Name {
        /// Everything but `xfId`.
        var attributes: String
        /// nil: not written.
        var sample: Int?
        var content = ""

        init(_ attributes: String, _ sample: Int?, content: String = "") {
            self.attributes = attributes
            self.sample = sample
            self.content = content
        }
    }

    struct Format {
        var attributes: String
        var sample: Int?
        var content = ""
    }

    var root = #"xmlns="\#(sheetML)" xmlns:xr="\#(revision)""#
    var fonts = #"<fonts count="2"><font><sz val="11"/></font><font><sz val="12"/></font></fonts>"#
    var samples: [String?]
    var formats: [Format]
    var names: [Name?]
    var rest =
        #"<dxfs count="1"><dxf><!-- a note --><font><b/></font></dxf></dxfs>"#
        + #"<extLst><ext uri="{EB79DEF2-80B8-43e5-95BD-54CBDDF9020C}"/></extLst>"#
    var sampleCount: String?
    var nameCount: String?
    /// The declaration and whatever else stands before the root.
    var head = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"

    var text: String {
        func number(_ sample: Int?) -> String { sample.map { " xfId=\"\($0)\"" } ?? "" }
        let samplesLeft = samples.compactMap(\.self).count
        let namesLeft = names.compactMap(\.self).count
        return head + "<styleSheet \(root)>\(fonts)\n<cellStyleXfs count=\"\(sampleCount ?? "\(samplesLeft)")\">"
            + samples.map { ($0 ?? "") + "\n" }.joined() + "</cellStyleXfs><cellXfs count=\"\(formats.count)\">"
            + formats.map { "<xf \($0.attributes)\(number($0.sample))>\($0.content)</xf>" }.joined()
            + "</cellXfs><cellStyles count=\"\(nameCount ?? "\(namesLeft)")\">"
            + names.map { name in
                guard let name else { return "\n" }
                let tag = "<cellStyle \(name.attributes)\(number(name.sample))"
                return (name.content.isEmpty ? tag + "/>" : "\(tag)>\(name.content)</cellStyle>") + "\n"
            }.joined() + "</cellStyles>\(rest)</styleSheet>"
    }

    /// Takes names and samples out and renumbers the rest, true or not.
    func removing(names goneNames: Set<Int>, samples goneSamples: Set<Int>) -> StyleSheetText {
        var copy = self
        func moved(_ sample: Int?) -> Int? {
            sample.map { sample in sample - goneSamples.count { $0 < sample } }
        }
        for index in names.indices {
            copy.names[index] = goneNames.contains(index) ? nil : copy.names[index]
            copy.names[index]?.sample = moved(names[index]?.sample)
        }
        for index in goneSamples { copy.samples[index] = nil }
        for index in formats.indices { copy.formats[index].sample = moved(formats[index].sample) }
        return copy
    }
}

private func sample(_ font: Int, fill: Int = 0) -> String {
    "<xf numFmtId=\"0\" fontId=\"\(font)\" fillId=\"\(fill)\" borderId=\"0\"><alignment vertical=\"top\"/></xf>"
}

/// Names stand in another order than their samples. `Old` and `Used once` go, with the samples 2 and 6.
private let source = StyleSheetText(
    samples: [
        sample(0), sample(1), sample(1, fill: 2), sample(0, fill: 3), sample(1, fill: 4),
        // without a name, and just like that of `Old`
        sample(1, fill: 2), sample(0, fill: 5), sample(1, fill: 6),
    ],
    formats: [
        .init(attributes: "fontId=\"0\"", sample: 0), .init(attributes: "fontId=\"1\"", sample: 1),
        .init(attributes: "fontId=\"1\" applyFont=\"1\"", sample: 7, content: "<protection locked=\"0\"/>"),
        .init(attributes: "fontId=\"0\"", sample: nil),
    ],
    names: [
        .init("name=\"Last\" xr:uid=\"{\(guid(1))}\"", 7), .init("name=\"Old\"", 2), .init("name=\"Held\"", 3),
        .init("name=\"Good\" builtinId=\"26\"", 4), .init("name=\"Normal\" builtinId=\"0\"", 0),
        .init("name=\"Foo\"", 1), .init("name=\"Used once\" xr:uid=\"{\(guid(2))}\"", 6),
        .init("name=\"Normal 2\"", nil),
    ])
private let goneNames: Set<Int> = [1, 6]
private let goneSamples: Set<Int> = [2, 6]
private let honest = source.removing(names: goneNames, samples: goneSamples)
private let honestOutcome = StyleOutcome(unusedNames: 2, mergedNames: 0, removedSamples: 2)

// MARK: - a book

struct StyleBookPart: Sendable {
    var name: String
    var type: String?
    var data: [UInt8]

    init(_ name: String, _ type: String?, _ text: String) {
        self.init(name, type, bytes: Array(text.utf8))
    }

    init(_ name: String, _ type: String?, bytes: [UInt8]) {
        self.name = name
        self.type = type
        data = bytes
    }
}

private let tableType = "application/vnd.openxmlformats-officedocument.spreadsheetml.table+xml"
private let table = StyleBookPart(
    "xl/tables/table1.xml", tableType,
    "<table xmlns=\"\(sheetML)\" id=\"1\" name=\"T\" displayName=\"T\" ref=\"A1:A2\" headerRowCellStyle=\"HELD\">"
        + "<tableColumns count=\"1\"><tableColumn id=\"1\" name=\"Old\"/></tableColumns></table>")
private func pivot(_ attribute: String) -> StyleBookPart {
    StyleBookPart(
        "xl/pivotTables/pivotTable1.xml", "application/vnd.openxmlformats-officedocument.spreadsheetml.pivotTable+xml",
        "<pivotTableDefinition xmlns=\"\(sheetML)\" name=\"P\" cacheId=\"1\" dataCaption=\"Values\" \(attribute)>"
            + "<location ref=\"A3:B4\" firstHeaderRow=\"1\" firstDataRow=\"1\" firstDataCol=\"1\"/></pivotTableDefinition>"
    )
}
private let plainSheet = "<worksheet xmlns=\"\(sheetML)\"><sheetData/></worksheet>"

private func parts(_ styles: [UInt8], sheet: [UInt8], _ extras: [StyleBookPart]) -> [PackagePart] {
    let type = "application/vnd.openxmlformats-officedocument.spreadsheetml."
    func relationships(_ list: [(String, String)]) -> String {
        "<Relationships xmlns=\"\(schemas)package/2006/relationships\">"
            + list.enumerated().map {
                "<Relationship Id=\"r\($0 + 1)\" Type=\"\(relations)/\($1.0)\" Target=\"\($1.1)\"/>"
            }.joined() + "</Relationships>"
    }
    var parts = [
        PackagePart(
            "[Content_Types].xml",
            "<Types xmlns=\"\(schemas)package/2006/content-types\"><Default Extension=\"rels\" "
                + "ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/>"
                + "<Default Extension=\"bin\" ContentType=\"application/octet-stream\"/>"
                + "<Override PartName=\"/xl/workbook.xml\" ContentType=\"\(type)sheet.main+xml\"/>"
                + "<Override PartName=\"/xl/worksheets/sheet1.xml\" ContentType=\"\(type)worksheet+xml\"/>"
                + "<Override PartName=\"/xl/styles.xml\" ContentType=\"\(type)styles+xml\"/>"
                + extras.compactMap { extra in
                    extra.type.map { "<Override PartName=\"/\(extra.name)\" ContentType=\"\($0)\"/>" }
                }.joined() + "</Types>"),
        PackagePart("_rels/.rels", relationships([("officeDocument", "xl/workbook.xml")])),
        PackagePart(
            "xl/workbook.xml",
            "<workbook xmlns=\"\(sheetML)\" xmlns:r=\"\(relations)\">"
                + "<sheets><sheet name=\"S\" sheetId=\"1\" r:id=\"r1\"/></sheets></workbook>"),
        PackagePart(
            "xl/_rels/workbook.xml.rels",
            relationships([("worksheet", "worksheets/sheet1.xml"), ("styles", "styles.xml")])),
        PackagePart("xl/worksheets/sheet1.xml", ""), PackagePart("xl/styles.xml", ""),
    ]
    parts[4].data = sheet
    parts[5].data = styles
    for extra in extras {
        var part = PackagePart(extra.name, "")
        part.data = extra.data
        parts.append(part)
    }
    return parts
}

private func utf16(_ text: String, bigEndian: Bool = false) -> [UInt8] {
    (bigEndian ? [0xFE, 0xFF] : [0xFF, 0xFE])
        + text.utf16.flatMap { bigEndian ? [UInt8($0 >> 8), UInt8($0 & 0xFF)] : [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
}

private func plan(_ outcome: StyleOutcome?) -> ExecutionPlan {
    let id = OpportunityID(rawValue: "STYLE-003")
    // of the edit L2 reads nothing
    let action = PartAction.editStyles(StyleSheetEdit())
    return ExecutionPlan(
        selected: [id],
        changes: [
            PlannedChange(
                part: stylesPart, action: action, contributions: [Contribution(opportunity: id, action: action)])
        ], scope: .full, requiredConfirmations: [], styles: outcome)
}

/// What L2 says of a copy with these styles and otherwise the same parts.
private func report(
    from old: [UInt8], to new: [UInt8], sheet: [UInt8] = Array(plainSheet.utf8), extras: [StyleBookPart] = [table],
    outcome: StyleOutcome? = honestOutcome
) async throws -> L2Report {
    try await withFile(zip(parts(old, sheet: sheet, extras)), extension: "xlsx") { before in
        try await withFile(zip(parts(new, sheet: sheet, extras)), extension: "xlsx") { after in
            let gate = await preflight(before, limits: ReadLimits(), log: QuietLog())
            let report = try await L2Validator.validate(
                result: try ReadOnlyFile(url: after), source: gate, plan: plan(outcome))
            return try #require(report)
        }
    }
}

private func differences(
    from old: [UInt8], to new: [UInt8], sheet: [UInt8] = Array(plainSheet.utf8), extras: [StyleBookPart] = [table],
    outcome: StyleOutcome? = honestOutcome
) async throws -> [L2Difference] {
    try await report(from: old, to: new, sheet: sheet, extras: extras, outcome: outcome).differences
}

private func differences(
    from old: StyleSheetText = source, to new: StyleSheetText = honest, sheet: [UInt8] = Array(plainSheet.utf8),
    extras: [StyleBookPart] = [table], outcome: StyleOutcome? = honestOutcome
) async throws -> [L2Difference] {
    try await differences(
        from: Array(old.text.utf8), to: Array(new.text.utf8), sheet: sheet, extras: extras, outcome: outcome)
}

private let refused = [L2Difference(part: stylesPart, check: .styles)]
private let unreadable = [L2Difference(part: stylesPart, check: .unreadable)]

// MARK: - copies that are fine

private let png: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

@Suite struct L2StyleTests {
    @Test func theHonestCopyPasses() async throws {
        #expect(try await differences() == [])
        // no sheet is read, and the report does not say that nothing was
        let report = try await report(from: Array(source.text.utf8), to: Array(honest.text.utf8))
        #expect(report == L2Report(sheetsChecked: 0, partsChecked: 1, differences: []))
    }

    struct Honest: Sendable, CustomTestStringConvertible {
        let testDescription: String
        var change: @Sendable (inout StyleSheetText) -> Void = { _ in }
        var sheet = Array(plainSheet.utf8)
        var extras: [StyleBookPart] = []
    }

    /// Design 5.2, section 15, and what else the module takes: the same change is in both books.
    @Test(arguments: [
        Honest(testDescription: "single quotes") { $0.names[1]?.attributes = "name = 'Old'" },
        Honest(testDescription: "a child in a style that stays") { $0.names[2]?.content = "<extLst/>" },
        Honest(testDescription: "an unknown attribute in a style that stays") {
            $0.names[2]?.attributes += " xmlns:q=\"urn:q\" q:uid=\"1\""
        },
        Honest(testDescription: "the known attributes") {
            $0.names[1]?.attributes += " iLevel=\"0\" hidden=\"1\" customBuiltin=\"0\""
        },
        Honest(testDescription: "xr:uid under another prefix, declared on the spot") {
            $0.names[1]?.attributes += " xmlns:rev=\"\(revision)\" rev:uid=\"{\(guid(9).lowercased())}\""
        },
        Honest(testDescription: "one uid on two styles that stay") {
            $0.names[2]?.attributes += " xr:uid=\"{\(guid(1))}\""
        },
        Honest(testDescription: "two unused names on one sample") { $0.names[3] = .init("name=\"Old too\"", 2) },
        Honest(testDescription: "a sample with all that is known") {
            $0.samples[2] =
                "<xf numFmtId=\"0\" fontId=\"1\" fillId=\"2\" borderId=\"0\" applyNumberFormat=\"0\" applyFont=\"1\" "
                + "applyFill=\"1\" applyBorder=\"1\" applyAlignment=\"1\" applyProtection=\"1\" quotePrefix=\"1\" "
                + "pivotButton=\"0\">\n<!-- a - note --> <alignment horizontal=\"left\" vertical=\"top\" textRotation=\"9\" "
                + "wrapText=\"1\" indent=\"1\" relativeIndent=\"1\" justifyLastLine=\"0\" shrinkToFit=\"0\" "
                + "readingOrder=\"1\"/><protection locked=\"0\" hidden=\"1\"></protection></xf>"
        },
        Honest(testDescription: "a sample that stays holds an extension") {
            $0.samples[3] = "<xf later=\"1\"><extLst/>text</xf>"
            $0.samples[5] = "<xf later=\"1\"><extLst/>text</xf>"
        },
        Honest(testDescription: "a name on sample 0 that stays") { $0.names[7] = .init("name=\"Normal 3\"", 0) },
        Honest(testDescription: "two styles of one name that stay") {
            $0.names[2] = .init("name=\"Twin\"", 3)
            $0.names[5] = .init("name=\"twin\"", 1)
        },
        Honest(testDescription: "wrong counts in the source") { _ in },
        Honest(testDescription: "a comment before the root") { $0.head += "<!-- saved by hand -->\n" },
        Honest(testDescription: "the words in the text of a cell", sheet: Array(text(cell: "CellStyle=\"Old\"").utf8)),
        Honest(testDescription: "a sheet in UTF-16", sheet: utf16(text(cell: "CellStyle=\"Old\""))),
        Honest(testDescription: "a sheet in UTF-16, high byte first", sheet: utf16(text(cell: "x"), bigEndian: true)),
        Honest(
            testDescription: "the words in the text of custom XML",
            extras: [StyleBookPart("customXml/item1.xml", "application/xml", "<a>dataCellStyle=\"Old\"</a>")]),
        Honest(
            testDescription: "the words in the text of the properties",
            extras: [StyleBookPart("docProps/custom.xml", "application/xml", "<a>dataCellStyle=\"Old\"</a>")]),
        Honest(
            testDescription: "the words in what is no markup",
            extras: [
                StyleBookPart("xl/b.bin", nil, "\u{1}<a dataCellStyle=\"Old\"/>"),
                StyleBookPart("xl/media/image2.png", "image/png", "\u{1}<a dataCellStyle=\"Old\"/>"),
            ]),
        Honest(
            testDescription: "a namespace called so",
            extras: [
                StyleBookPart(
                    "xl/a.xml", "application/xml",
                    "<a xmlns=\"urn:schemas-microsoft-com:x\" xmlns:myCellStyle=\"Old\"/>")
            ]),
        Honest(
            testDescription: "the name of another style, and a name in a place Excel knows",
            extras: [
                StyleBookPart(
                    "xl/a.xml", "application/xml",
                    "<a xmlns=\"\(sheetML)\" style=\"Old\" errorStyle=\"Old\" defaultPivotStyle=\"Old\" name=\"Old\">Old</a>"
                )
            ]),
        Honest(
            testDescription: "a longer text and a longer value in markup that is not of Office",
            extras: [StyleBookPart("customXml/item1.xml", "application/xml", "<a b=\"Old one\">Old <b/>.Old</a>")]),
        Honest(
            testDescription: "XML of Office nobody can read that says nothing of styles",
            extras: [StyleBookPart("xl/a.xml", "application/xml", "<a xmlns=\"\(sheetML)\"><b></a>")]),
        Honest(
            testDescription: "the uid in a picture",
            extras: [StyleBookPart("xl/media/image1.png", "image/png", bytes: png + Array("{\(guid(2))}".utf8))]),
    ])
    func whatTheModuleTakesPasses(book: Honest) async throws {
        var old = source
        book.change(&old)
        var names = goneNames
        if old.names[3]?.attributes == "name=\"Old too\"" { names.insert(3) }
        var new = old.removing(names: names, samples: goneSamples)
        if book.testDescription.hasPrefix("wrong counts") {
            old.sampleCount = "3"
            old.nameCount = "70000"
            new.sampleCount = nil
        }
        let outcome = StyleOutcome(unusedNames: names.count, mergedNames: 0, removedSamples: 2)
        #expect(
            try await differences(
                from: old, to: new, sheet: book.sheet, extras: [table] + book.extras, outcome: outcome)
                == [])
    }

    private static func text(cell: String) -> String {
        "<worksheet xmlns=\"\(sheetML)\"><sheetData><row r=\"1\"><c r=\"A1\" t=\"inlineStr\"><is><t>\(cell)</t></is>"
            + "</c></row></sheetData></worksheet>"
    }

    /// The prefix of the main namespace is any.
    @Test func aPrefixIsNoDifference() async throws {
        func prefixed(_ sheet: StyleSheetText) -> [UInt8] {
            var sheet = sheet
            sheet.root = sheet.root.replacing("xmlns=", with: "xmlns:x=")
            let text = sheet.text.replacing(#/<(/?)([a-zA-Z])/#) { "<\($0.1)x:\($0.2)" }
            return Array(text.utf8)
        }
        #expect(try await differences(from: prefixed(source), to: prefixed(honest)) == [])
    }

    /// Without `@count` there is nothing to correct.
    @Test func aMissingCountStaysMissing() async throws {
        func bare(_ sheet: StyleSheetText) -> [UInt8] {
            Array(sheet.text.replacing(#/(<cellStyle(?:Xfs|s)) count="\d+"/#) { $0.1 }.utf8)
        }
        #expect(try await differences(from: bare(source), to: bare(honest)) == [])
        #expect(try await differences(from: bare(source), to: Array(honest.text.utf8)) == refused)
    }

    // MARK: copies that are not

    struct Tampering: Sendable, CustomTestStringConvertible {
        let testDescription: String
        var before: @Sendable (inout StyleSheetText) -> Void = { _ in }
        var names = goneNames
        var samples = goneSamples
        var after: @Sendable (inout StyleSheetText) -> Void = { _ in }
        var extras: [StyleBookPart] = [table]
        var expected = refused
    }

    /// Design 5.2, section 15. The numbers of the plan are those of the copy: nothing but the rule may refuse it.
    @Test(arguments: [
        Tampering(testDescription: "a name a table holds", names: [1, 2, 6], samples: [2, 3, 6]),
        Tampering(
            testDescription: "a name another part holds",
            extras: [table, StyleBookPart("xl/a.xml", "application/vnd.x+xml", "<a><b pivotCELLSTYLE='&#79;ld'/></a>")]),
        Tampering(
            testDescription: "a name held under a prefix, in VML",
            extras: [
                table, StyleBookPart("xl/a.vml", nil, "<a xmlns:q='urn:q' xmlns:myCellStyle='x' q:cellStyle='OLD'/>"),
            ]),
        Tampering(testDescription: "the style of a pivot table", extras: [table, pivot("pivotTableStyle=\"Old\"")]),
        Tampering(testDescription: "the style it left behind", extras: [table, pivot("vacatedStyle='old'")]),
        Tampering(testDescription: "the style of its filters", extras: [table, pivot("pageStyle = \"&#x4F;ld\"")]),
        Tampering(testDescription: "an attribute nobody knows", extras: [table, pivot("styleOfTotals=\"Old\"")]),
        Tampering(
            testDescription: "a value under a prefix that is not of Office",
            extras: [table, pivot("xmlns:q=\"urn:q\" q:look=\"Old\"")]),
        Tampering(
            testDescription: "a value in markup without a namespace",
            extras: [table, StyleBookPart("customXml/item1.xml", "application/xml", "<a><b look=\"OLD\"/></a>")]),
        Tampering(
            testDescription: "a text in markup that is not of Office",
            extras: [table, StyleBookPart("customXml/item1.xml", "application/xml", "<a><b/><!-- x -->Old</a>")]),
        Tampering(
            testDescription: "markup that is not of Office and that nobody can read",
            extras: [table, StyleBookPart("xl/a.xml", "application/xml", "<a><b></a>")],
            expected: [L2Difference(part: PartName(rawValue: "/xl/a.xml"), check: .unreadable)]),
        Tampering(
            testDescription: "a name held in UTF-16",
            extras: [
                table,
                StyleBookPart(
                    "xl/a.xml", "application/xml",
                    bytes: utf16("<?xml version=\"1.0\" encoding=\"UTF-16\"?><a dataCellStyle=\"old\"/>")),
            ]),
        Tampering(
            testDescription: "a name held, in Russian and in another case",
            before: { $0.names[1]?.attributes = "name=\"Старый &amp; ёж\"" },
            extras: [table, StyleBookPart("xl/a.xml", "application/xml", "<a dataCellStyle=\"СТАРЫЙ &amp; ЁЖ\"/>")]),
        Tampering(
            testDescription: "a name a table under customXml holds",
            extras: [StyleBookPart("customXml/table1.xml", tableType, "<table dataCellStyle=\"Old\"/>")]),
        Tampering(
            testDescription: "a name a table under docProps holds",
            extras: [StyleBookPart("docProps/table1.xml", tableType, "<table dataCellStyle=\"Old\"/>")]),
        Tampering(
            testDescription: "a name a part not called XML holds",
            extras: [StyleBookPart("xl/t.dat", "application/octet-stream", " <table dataCellStyle=\"Old\"/>")]),
        Tampering(
            testDescription: "a name something called a picture holds, in UTF-16",
            extras: [StyleBookPart("xl/a.png", "image/png", bytes: utf16("<table dataCellStyle=\"Old\"/>"))]),
        Tampering(
            testDescription: "a name held in another spelling",
            extras: [table, StyleBookPart("xl/a.xml", "application/xml", "<a dataCellStyle=\"_x004F_ld\"/>")]),
        Tampering(
            testDescription: "a name in another spelling",
            before: { $0.names[1]?.attributes = "name=\"O_x006C_d\"" },
            extras: [table, StyleBookPart("xl/a.xml", "application/xml", "<a dataCellStyle=\"Old\"/>")]),
        Tampering(
            testDescription: "one of two styles of a name, the other in use",
            before: {
                $0.names[1] = .init("name=\"Twin\"", 2)
                $0.names[2] = .init("name=\"Twin\"", 1)
            }),
        Tampering(
            testDescription: "one of two styles of a name, in another spelling",
            before: {
                $0.names[1] = .init("name=\"T_x0077_in\"", 2)
                $0.names[2] = .init("name=\"twin\"", 3)
            }),
        Tampering(
            testDescription: "nobody says which style is Normal",
            before: { $0.names[4]?.attributes = "name=\"Normal\"" }),
        Tampering(
            testDescription: "markup under another type in an encoding nobody knows",
            extras: [
                table, StyleBookPart("xl/a.dat", nil, "<?xml version=\"1.0\" encoding=\"UTF-7\"?><a/>"),
            ], expected: [L2Difference(part: PartName(rawValue: "/xl/a.dat"), check: .unreadable)]),
        Tampering(testDescription: "an instruction in a style", before: { $0.names[1]?.content = "<?p x?>" }),
        Tampering(testDescription: "a built-in style", names: [1, 3, 6], samples: [2, 4, 6]),
        Tampering(testDescription: "a name on sample 0", names: [1, 6, 7]),
        Tampering(testDescription: "a style a format is on", names: [1, 5, 6]),
        Tampering(testDescription: "a format on the next sample", after: { $0.formats[1].sample = 2 }),
        Tampering(
            testDescription: "two formats change samples",
            after: {
                $0.formats[1].sample = 5
                $0.formats[2].sample = 1
            }),
        Tampering(
            testDescription: "two names change samples of one look",
            before: { $0.samples[4] = $0.samples[3] },
            after: {
                $0.names[2]?.sample = 3
                $0.names[3]?.sample = 2
            }),
        Tampering(testDescription: "a sample without a name changes", after: { $0.samples[5] = sample(0) }),
        Tampering(
            testDescription: "a name on sample 0 that no format is on",
            before: { for index in $0.formats.indices { $0.formats[index].sample = 1 } }, names: [1, 6, 7]),
        Tampering(testDescription: "a format loses its style", after: { $0.formats[1].sample = 0 }),
        Tampering(testDescription: "a format gets a number it had not", after: { $0.formats[3].sample = 0 }),
        Tampering(testDescription: "a name on the next sample", after: { $0.names[2]?.sample = 3 }),
        Tampering(testDescription: "two samples change places", after: { $0.samples.swapAt(1, 3) }),
        Tampering(testDescription: "two names change places", after: { $0.names.swapAt(2, 3) }),
        Tampering(testDescription: "another font", after: { $0.fonts = $0.fonts.replacing("12", with: "13") }),
        Tampering(testDescription: "another sample", after: { $0.samples[1] = sample(0) }),
        Tampering(testDescription: "another format", after: { $0.formats[1].attributes = "fontId=\"0\"" }),
        Tampering(testDescription: "a name of another case", after: { $0.names[5]?.attributes = "name=\"foo\"" }),
        Tampering(testDescription: "a format less", after: { $0.formats.removeLast() }),
        Tampering(testDescription: "a name more", names: [1, 6], after: { $0.names.append(.init("name=\"New\"", 1)) }),
        // the sample 5 is like the sample 2, and the numbers of the plan are right
        Tampering(testDescription: "a sample without a name", samples: [5, 6]),
        Tampering(testDescription: "a sample without its name", names: [1], samples: goneSamples),
        Tampering(
            testDescription: "extLst of the style sheet", after: { $0.rest = $0.rest.replacing("EB79", with: "EB78") }),
        Tampering(testDescription: "a note in a dxf", after: { $0.rest = $0.rest.replacing("a note", with: "a word") }),
        Tampering(testDescription: "wrong count of names", after: { $0.nameCount = "8" }),
        Tampering(testDescription: "wrong count of samples", after: { $0.sampleCount = "8" }),
        Tampering(
            testDescription: "an extension",
            before: { $0.names[1]?.content = "<extLst><ext uri=\"{\(guid(7))}\"/></extLst>" }),
        Tampering(
            testDescription: "an unknown attribute", before: { $0.names[1]?.attributes += " later=\"1\"" }),
        Tampering(
            testDescription: "uid of a foreign namespace",
            before: { $0.names[1]?.attributes += " xmlns:q=\"urn:q\" q:uid=\"{\(guid(3))}\"" }),
        Tampering(
            testDescription: "xr is not the revision there",
            before: { $0.names[6]?.attributes += " xmlns:xr=\"urn:q\"" }),
        Tampering(
            testDescription: "uid that is no GUID",
            before: { $0.names[1]?.attributes += " xr:uid=\"{0A1B2C3D}\"" }),
        Tampering(
            testDescription: "uid on two styles",
            before: { $0.names[1]?.attributes += " xr:uid=\"{\(guid(1).lowercased())}\"" }),
        Tampering(
            testDescription: "uid in the rest of the style sheet",
            before: { $0.rest = $0.rest.replacing("</dxfs>", with: "</dxfs><!-- \(guid(2)) -->") }),
        Tampering(
            testDescription: "uid in custom XML",
            extras: [table, StyleBookPart("customXml/item1.xml", "application/xml", "<a>\(guid(2).lowercased())</a>")]),
        Tampering(
            testDescription: "uid in what only the type calls a picture",
            extras: [table, StyleBookPart("xl/media/image1.png", "image/png", bytes: [1] + Array(guid(2).utf8))]),
        Tampering(
            testDescription: "uid in a binary part, in UTF-16",
            extras: [table, StyleBookPart("xl/a.bin", nil, bytes: [0, 7, 1] + utf16(guid(2)))]),
        Tampering(
            testDescription: "uid in a binary part, in UTF-16 with the high byte first",
            extras: [table, StyleBookPart("xl/a.bin", nil, bytes: [0] + utf16(guid(2), bigEndian: true))]),
        Tampering(
            testDescription: "a part with the words nobody can read",
            extras: [table, StyleBookPart("xl/a.xml", "application/xml", "<a dataCellStyle=\"x\"><b></a>")],
            expected: [L2Difference(part: PartName(rawValue: "/xl/a.xml"), check: .unreadable)]),
        Tampering(
            testDescription: "a part in an encoding nobody knows",
            extras: [table, StyleBookPart("xl/a.xml", "application/xml", bytes: Array(utf16("<a/>").dropFirst(2)))],
            expected: [L2Difference(part: PartName(rawValue: "/xl/a.xml"), check: .unreadable)]),
    ])
    func aTamperedCopyIsRefused(tampering: Tampering) async throws {
        var old = source
        tampering.before(&old)
        var new = old.removing(names: tampering.names, samples: tampering.samples)
        tampering.after(&new)
        let outcome = StyleOutcome(
            unusedNames: old.names.count - new.names.compactMap(\.self).count, mergedNames: 0,
            removedSamples: old.samples.count - new.samples.compactMap(\.self).count)
        #expect(
            try await differences(from: old, to: new, extras: tampering.extras, outcome: outcome) == tampering.expected)
    }

    /// A project is known by its bytes, a macro sheet by its root: neither the name of the part nor its type is asked.
    @Test(arguments: [
        ("xl/vbaProject.bin", "application/vnd.ms-office.vbaProject"), ("customXml/a.dat", "text/plain"),
        ("xl/media/image1.png", "image/png"), ("xl/a.xml", "application/xml"),
    ])
    func aNameInAProjectIsRefused(_ path: String, _ type: String) async throws {
        // it says `Old look` in a comment, and a piece of a longer word counts
        let project = StyleBookPart(path, type, bytes: try await macros(of: "neg_macro_comment.xlsm"))
        #expect(try await differences(extras: [table, project]).contains(refused[0]))
        // and here none of the names that went
        let other = StyleBookPart(path, type, bytes: try await macros(of: "pos_macro_says_name.xlsm"))
        #expect(try await !differences(extras: [table, other]).contains(refused[0]))
    }

    /// The ways a macro may write a name: another case, quotes written twice, `_xHHHH_`, a form.
    @Test(arguments: [
        ("мой СТИЛЬ", true), ("Big &quot;red&quot;", true), ("_x0042_lue one", true), ("In form", true),
        ("Blue  one", false),
    ])
    func theNameAsAMacroWritesIt(name: String, isRefused: Bool) async throws {
        var old = source
        old.names[1]?.attributes = "name=\"\(name)\""
        let project = StyleBookPart("a.bin", nil, bytes: try await macros(of: "pos_macro_says_name.xlsm"))
        let copy = old.removing(names: goneNames, samples: goneSamples)
        #expect(try await differences(from: old, to: copy, extras: [table, project]) == (isRefused ? refused : []))
    }

    /// The user is asked about macros nobody can read; L2 has nothing to say of them.
    @Test func macrosNobodyCanReadAreNoRefusal() async throws {
        let project = try await macros(of: "pos_macro_unreadable.xlsm")
        for bytes in [project, Array(project.prefix(600)), Array(project.prefix(8))] {
            #expect(
                try await differences(extras: [table, StyleBookPart("xl/vbaProject.bin", nil, bytes: bytes)]) == [])
        }
    }

    @Test(arguments: [
        ("<macrosheet xmlns=\"\(sheetML)\"><f>APPLY.STYLE(&quot;OLD&quot;)</f></macrosheet>", true),
        ("<x:macrosheet xmlns:x=\"urn:x\"><a><b>used </b><v>Used<!-- --> once</v></a></x:macrosheet>", true),
        ("<macrosheet xmlns=\"\(sheetML)\"><f>APPLY.STYLE(&quot;Used&quot;)</f></macrosheet>", false),
        ("<macrosheet xmlns=\"\(sheetML)\"><f a=\"Old\">1</f></macrosheet>", false),
        ("<macrom:macrosheet xmlns:macrom=\"urn:x\"><f>Old</f></macrom:macrosheet>", true),
        ("<note xmlns=\"\(sheetML)\" about=\"macrosheet\">Old</note>", false),
        ("<macrosheets xmlns=\"\(sheetML)\">Old</macrosheets>", false),
        (
            "<!-- \(String(repeating: "long ", count: 2_000))--><macrosheet xmlns=\"\(sheetML)\"><f>Old</f></macrosheet>",
            true
        ),
        (
            "<!-- \(String(repeating: "long ", count: 2_000))--><note xmlns=\"\(sheetML)\" a=\"macrosheet\">Old</note>",
            false
        ),
    ])
    func aNameOnAMacroSheet(text: String, isRefused: Bool) async throws {
        for bytes in [Array(text.utf8), utf16(text), utf16(text, bigEndian: true)] {
            let part = StyleBookPart("xl/odd/part.xml", "application/xml", bytes: bytes)
            #expect(try await differences(extras: [table, part]) == (isRefused ? refused : []))
        }
    }

    @Test func aMacroSheetNobodyCanReadSaysNoName() async throws {
        let part = StyleBookPart("xl/odd/part.xml", "application/xml", "<macrosheet xmlns=\"\(sheetML)\"><f>1</f>")
        #expect(try await differences(extras: [table, part]) == [])
    }

    /// `vbaProject.bin` of a fixture.
    private func macros(of file: String) async throws -> [UInt8] {
        let gate = await preflight(Fixtures.url("STYLE-003/\(file)"), limits: ReadLimits(), log: QuietLog())
        return try #require(gate.package).stream(PartName(rawValue: "/xl/vbaProject.bin")).readAll(maxBytes: 1 << 20)
    }

    /// It would be gone with the sample: unknown content is never deleted.
    @Test(arguments: [
        "<xf><extLst/></xf>", "<xf><alignment/><extLst><ext uri=\"u\"/></extLst></xf>", "<xf later=\"1\"/>",
        "<xf xmlns:q=\"urn:q\" q:fontId=\"1\"/>", "<xf><alignment later=\"1\"/></xf>",
        "<xf><protection vertical=\"top\"/></xf>", "<xf><protection><alignment/></protection></xf>",
        "<xf><q:alignment xmlns:q=\"urn:q\"/></xf>", "<xf>text</xf>", "<xf><!-- a --> text<alignment/></xf>",
        "<xf><alignment/><![CDATA[ ]]></xf>",
    ])
    func aSampleWithUnknownContentDoesNotGo(content: String) async throws {
        var old = source
        old.samples[2] = content
        let new = old.removing(names: goneNames, samples: goneSamples)
        #expect(try await differences(from: old, to: new) == refused)
    }

    /// The same copy, and a plan that says something else.
    @Test func theNumbersOfThePlanAreCompared() async throws {
        let counts = [L2Difference(part: stylesPart, check: .counts)]
        for outcome in [
            StyleOutcome(unusedNames: 1, mergedNames: 0, removedSamples: 2),
            StyleOutcome(unusedNames: 2, mergedNames: 0, removedSamples: 1),
            StyleOutcome(unusedNames: 1, mergedNames: 1, removedSamples: 2),
        ] {
            #expect(try await differences(outcome: outcome) == counts)
        }
        #expect(try await differences(to: source) == counts)
        #expect(try await differences(outcome: nil) == unreadable)
    }

    // MARK: style sheets nobody can judge

    @Test(arguments: [
        ("a number with spaces", "xfId=\"7\"", "xfId=\" 7 \""), ("a number with a sign", "xfId=\"7\"", "xfId=\"+7\""),
        ("a number as a reference", "xfId=\"7\"", "xfId=\"&#55;\""), ("no number", "xfId=\"7\"", "xfId=\"\""),
        ("a number past 32 bits", "xfId=\"7\"", "xfId=\"4294967296\""),
        ("a number of eleven digits", "xfId=\"7\"", "xfId=\"00000000007\""),
        ("a number past the list", "xfId=\"7\"", "xfId=\"8\""),
        ("a sample with a number", "<xf numFmtId", "<xf xfId=\"0\" numFmtId"),
        ("a second list of names", "<dxfs", "<cellStyles><cellStyle name=\"Z\" xfId=\"0\"/></cellStyles><dxfs"),
        ("a second list of formats", "<dxfs", "<cellXfs/><dxfs"),
        ("a stray xf", "<dxfs", "<other><xf/></other><dxfs"),
        ("a stray cellStyle", "<dxfs", "<cellStyle name=\"Z\" xfId=\"0\"/><dxfs"),
        ("a foreign element in a list", "<cellStyle name=\"Old", "<other/><cellStyle name=\"Old"),
        ("an alternative in a list", "</cellXfs>", "<q:xf xmlns:q=\"urn:q\"/></cellXfs>"),
        ("broken markup", "</cellStyles>", "</cellStyle>"), ("cut short", "</styleSheet>", ""),
        ("no list of names", "cellStyles", "cellStylez"), ("no list of samples", "cellStyleXfs", "cellStyleXfz"),
        ("another root", "styleSheet", "stylesheet"),
        ("a declaration of types", "<styleSheet", "<!DOCTYPE a><styleSheet"),
    ])
    func whatCannotBeReadIsRefused(what: String, find: String, put: String) async throws {
        func changed(_ sheet: StyleSheetText) -> [UInt8] { Array(sheet.text.replacing(find, with: put).utf8) }
        #expect(try await differences(from: changed(source), to: changed(honest)) == unreadable, "\(what)")
    }

    @Test func aStyleSheetInUTF16IsRefused() async throws {
        #expect(try await differences(from: utf16(source.text), to: utf16(honest.text)) == unreadable)
    }

    @Test func aListHasALimit() throws {
        func read(_ count: Int, _ list: String, _ item: String) throws -> L2StyleSheet {
            var text = "<styleSheet xmlns=\"\(sheetML)\"><cellStyleXfs><xf/></cellStyleXfs>"
            text += "<cellXfs/><cellStyles><cellStyle/></cellStyles></styleSheet>"
            text = text.replacing("<\(list)/>", with: "<\(list)></\(list)>")
            text = text.replacing("</\(list)>", with: String(repeating: item, count: count) + "</\(list)>")
            return try L2StyleSheet.read(MemoryByteSource(Array(text.utf8)), limits: ReadLimits(), itemLimit: 100)
        }
        #expect(try read(99, "cellStyles", "<cellStyle/>").names.count == 100)
        #expect(try read(99, "cellStyleXfs", "<xf/>").samples.count == 100)
        #expect(try read(100, "cellXfs", "<xf/>").formats.count == 100)
        #expect(throws: SheetFormError.self) { try read(100, "cellStyles", "<cellStyle/>") }
        #expect(throws: SheetFormError.self) { try read(100, "cellStyleXfs", "<xf/>") }
        #expect(throws: SheetFormError.self) { try read(101, "cellXfs", "<xf/>") }
    }

    // MARK: the search

    /// A part comes in chunks of any size: a word is found wherever the chunk ends, and a GUID is counted once.
    @Test(arguments: [1, 2, 7, 35, 36, 71, 72, 73, 1_000])
    func wordsOnTheSeamAreFound(chunk: Int) throws {
        let wanted = try #require(L2StyleID("{\(guid(5))}"))
        for lead in [0, 1, 30, 64, 65, 66, 71, 200] {
            for text in ["dataCELLstyle=", "x"] {
                let whole = String(repeating: "y-", count: lead) + guid(5) + text + guid(5).lowercased() + "-y"
                for bytes in [Array(whole.utf8), utf16(whole), utf16(whole, bigEndian: true)] {
                    var search = L2StyleSearch(ids: [wanted], chunk: chunk)
                    try search.read(Pieces(bytes, chunk))
                    #expect(search.counts == [wanted: 2], "\(chunk) \(lead)")
                    #expect(search.mayNameStyle == (text != "x"), "\(chunk) \(lead)")
                }
            }
        }
    }

    /// What every book has does not make the search read a part once more, wherever a chunk ends.
    @Test(arguments: [80, 200, 1_000])
    func whatIsNoNameIsPassed(chunk: Int) throws {
        let head = "<a xmlns=\"\(sheetML)\" xmlns:xr='http://schemas.microsoft.com/office/2014/revision'>"
        for (text, mayName) in [
            ("<col style=\"5\"/>", false), ("<b errorStyle='stop'/><c:style val=\"2\"/>", false),
            ("<t>my style = 5</t><tableStyleInfo name=\"x\"/>", false), ("<b pageStyle=\"x\"/>", true),
            ("<b STYLE=\"x\"/>", true), ("<b xmlns:q=\"urn:q\"/>", true), ("<b xmlns=\"\"/>", true),
        ] {
            var search = L2StyleSearch(ids: [], chunk: chunk)
            try search.read(MemoryByteSource(Array((head + String(repeating: " ", count: 90) + text).utf8)))
            #expect(search.declaresNamespace || search.mayNameStyle)
            if mayName || chunk == 1_000 { #expect(search.mayNameStyle == mayName, "\(text)") }
        }
        var search = L2StyleSearch(ids: [])
        try search.read(MemoryByteSource(Array("<a b=\"xmlns\"/>".utf8)))
        #expect(!search.declaresNamespace && !search.mayNameStyle)
    }

    /// Without a merge the cells keep their names, whatever a formula asks.
    @Test func anUnusedNameMayGoWhateverAFormulaAsks() async throws {
        let part = StyleBookPart("xl/odd/part.xml", "application/xml", "<a><f>GET.CELL(40,A1)</f></a>")
        #expect(try await differences(extras: [table, part]) == [])
    }

    @Test(arguments: [1, 2, 7, 33, 34, 70, 71, 1_000])
    func aCallOnTheSeamIsFound(chunk: Int) throws {
        for (text, isCall) in [("GET.CELL(", true), ("evaluate  (", true), ("VALUATE(", false), ("Get.cell", false)] {
            for lead in [0, 1, 8, 65, 70] {
                let whole = String(repeating: "(", count: lead) + text + " y"
                for bytes in [Array(whole.utf8), utf16(whole), utf16(whole, bigEndian: true)] {
                    var search = L2StyleSearch(ids: [], chunk: chunk)
                    try search.read(Pieces(bytes, chunk))
                    #expect(search.mayAskStyleName == isCall, "\(text) \(lead)")
                }
            }
        }
    }

    /// However many blanks stand before the bracket, wherever a chunk ends; what else is looked for is counted once.
    @Test(arguments: [1, 2, 7, 33, 70, 71, 1_000])
    func anyNumberOfBlanksIsPassed(chunk: Int) throws {
        let wanted = try #require(L2StyleID("{\(guid(5))}"))
        for count in [8, 9, 10, 69, 70, 71, 72, 400] {
            for (word, isCall) in [("GET.CELL", true), ("evaluate", true), ("VALUATE", false), ("evaluate)", false)] {
                let whole = guid(5) + " " + word + String(repeating: " ", count: count) + "(40) " + guid(5)
                for bytes in [Array(whole.utf8), utf16(whole), utf16(whole, bigEndian: true)] {
                    var search = L2StyleSearch(ids: [wanted], chunk: chunk)
                    try search.read(Pieces(bytes, chunk))
                    #expect(search.mayAskStyleName == isCall, "\(word) \(count)")
                    #expect(search.counts == [wanted: 2], "\(word) \(count)")
                }
            }
        }
    }

    /// A call that the bytes do not show is suspected wherever a chunk ends; what every book has is not.
    @Test(arguments: [1, 2, 7, 33, 70, 71, 1_000])
    func aHiddenCallIsSuspected(chunk: Int) throws {
        for (text, isSuspected) in [
            ("EVALUATE&#40;", true), ("EV&#65;LUATE(", true), ("get&#x2E;cell(", true), ("&#x0000000000000045;V", true),
            ("evaluate&#10;(", true), ("evaluate \n&#x20;", true), ("EVAL<!-- x -->UATE(", true),
            ("EVALUATE<![CDATA[(]]>", true), ("EVALUATE<?x y?>(", true), ("<?xmlx?>", true),
            ("<?xml version=\"1.0\"?>", false), ("a&#10;(b&#xD;)", false), ("Sheet1!A1?&amp;&#8230;&#1040;", false),
        ] {
            for lead in [0, 1, 8, 65, 70] {
                let whole = String(repeating: "-", count: lead) + text + "<a/>"
                for bytes in [Array(whole.utf8), utf16(whole), utf16(whole, bigEndian: true)] {
                    var search = L2StyleSearch(ids: [], chunk: chunk)
                    try search.read(Pieces(bytes, chunk))
                    #expect(search.mayAskStyleName == isSuspected, "\(text) \(lead)")
                }
            }
        }
    }

    private final class Pieces: ByteSource {
        private var bytes: ArraySlice<UInt8>
        private let size: Int

        init(_ bytes: [UInt8], _ size: Int) {
            self.bytes = bytes[...]
            self.size = size
        }

        func read(into buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
            let piece = bytes.prefix(min(size, buffer.count))
            buffer.copyBytes(from: piece)
            bytes = bytes.dropFirst(piece.count)
            return piece.count
        }
    }

    @Test func theSearchStopsWhenTheTaskIsCancelled() async throws {
        try await withFile(
            zip(parts(Array(source.text.utf8), sheet: Array(plainSheet.utf8), [table])), extension: "xlsx"
        ) {
            before in
            try await withFile(
                zip(parts(Array(honest.text.utf8), sheet: Array(plainSheet.utf8), [table])), extension: "xlsx"
            ) {
                after in
                let gate = await preflight(before, limits: ReadLimits(), log: QuietLog())
                let error = await Task { () -> L2Error? in
                    withUnsafeCurrentTask { $0?.cancel() }
                    do {
                        _ = try await L2Validator.validate(
                            result: try ReadOnlyFile(url: after), source: gate, plan: plan(honestOutcome))
                        return nil
                    } catch {
                        return error as? L2Error
                    }
                }.value
                #expect(error == .cancelled)
                let inSearch = await Task { () -> Bool in
                    withUnsafeCurrentTask { $0?.cancel() }
                    var search = L2StyleSearch(ids: [])
                    do throws(SheetFormError) {
                        try search.read(MemoryByteSource([1]))
                        return false
                    } catch {
                        if case .cancelled = error { return true }
                        return false
                    }
                }.value
                #expect(inSearch)
            }
        }
    }

    // MARK: the fixtures of the card

    private struct Expectation: Decodable {
        let offered: Bool
        let removed: [String]
        let samplesAfter: Int?
    }

    /// The copy is cut by the names of `expected.json`, which was written by hand.
    @Test func theFixturesPass() async throws {
        let expected = try JSONDecoder().decode(
            [String: Expectation].self, from: Data(contentsOf: Fixtures.url("STYLE-003/expected.json")))
        var checked = 0
        for (file, expectation) in expected where expectation.offered {
            let url = Fixtures.url("STYLE-003/\(file)")
            let archive = try ReadOnlyFile(url: url)
            let index = try ZipArchiveReader.read(archive, limits: ReadLimits())
            let package = ZipPackage(
                file: archive, index: index, limits: ReadLimits(), budget: DecompressionBudget(limit: .max))
            var parts = try index.entries.map { entry -> PackagePart in
                var part = PackagePart(entry.entryName, "")
                part.data = try package.stream(try #require(entry.part)).readAll(maxBytes: 1 << 24)
                return part
            }
            let position = try #require(parts.firstIndex { $0.name == "xl/styles.xml" })
            let (text, samplesGone) = try cut(
                String(decoding: parts[position].data, as: UTF8.self), Set(expectation.removed))
            parts[position].data = Array(text.utf8)
            let outcome = StyleOutcome(
                unusedNames: expectation.removed.count, mergedNames: 0, removedSamples: samplesGone)
            let gate = await preflight(url, limits: ReadLimits(), log: QuietLog())
            try await withFile(zip(parts), extension: url.pathExtension) { copy in
                let report = try await L2Validator.validate(
                    result: try ReadOnlyFile(url: copy), source: gate, plan: plan(outcome))
                #expect(try #require(report).differences == [], "\(file)")
            }
            checked += 1
        }
        #expect(checked >= 15)
    }

    private func cut(_ text: String, _ removed: Set<String>) throws -> (String, Int) {
        let name = #/<cellStyle [^>]*?(?:\/>|>.*?<\/cellStyle>)/#
        func attribute(_ key: String, _ element: Substring) -> String? {
            element.firstRange(of: " \(key)=\"").map { String(element[$0.upperBound...].prefix { $0 != "\"" }) }
        }
        func sample(_ element: Substring) -> Int { attribute("xfId", element).flatMap { Int($0) } ?? 0 }
        let all = text.matches(of: name).map(\.output)
        let left = all.filter { !removed.contains(attribute("name", $0) ?? "") }
        #expect(all.count - left.count == removed.count)
        let gone = Set(all.map(sample)).subtracting(left.map(sample))
        func section(_ tag: String) throws -> Range<String.Index> {
            let start = try #require(text.firstRange(of: "<\(tag) "))
            let end = try #require(text.firstRange(of: "</\(tag)>"))
            return start.lowerBound..<end.upperBound
        }
        func renumbered(_ part: some StringProtocol) -> String {
            String(part).replacing(#/xfId="(\d+)"/#) { match in
                let old = Int(match.1) ?? 0
                return "xfId=\"\(old - gone.count { $0 < old })\""
            }
        }
        let (samples, formats, names) = (try section("cellStyleXfs"), try section("cellXfs"), try section("cellStyles"))
        var ordinal = -1
        let count = text[samples].matches(of: #/<xf /#).count
        let newSamples = text[samples].replacing(#/<xf [^>]*?(?:\/>|>.*?<\/xf>)/#) { match in
            ordinal += 1
            return gone.contains(ordinal) ? "" : String(match.output)
        }.replacing(#/count="\d+"/#, with: "count=\"\(count - gone.count)\"")
        let newNames = renumbered(
            text[names].replacing(name) { left.contains($0.output) ? String($0.output) : "" }
                .replacing(#/count="\d+"/#, with: "count=\"\(left.count)\""))
        #expect(samples.upperBound <= formats.lowerBound && formats.upperBound <= names.lowerBound)
        return (
            text[..<samples.lowerBound] + newSamples + text[samples.upperBound..<formats.lowerBound]
                + renumbered(text[formats]) + text[formats.upperBound..<names.lowerBound] + newNames
                + text[names.upperBound...], gone.count
        )
    }
}

// MARK: - merged names (design 5.2, sections 5 and 15)

/// `Keep`, `Twin` and a sample without a name look alike; `Other` and `Normal` do not look like them.
private let twins = StyleSheetText(
    samples: [sample(0), sample(1), sample(1), sample(0, fill: 3), sample(1)],
    formats: [
        .init(attributes: "fontId=\"0\"", sample: 0), .init(attributes: "fontId=\"1\"", sample: 1),
        .init(attributes: "fontId=\"1\"", sample: 2), .init(attributes: "fontId=\"0\"", sample: 3),
    ],
    names: [
        .init("name=\"Normal\" builtinId=\"0\"", 0), .init("name=\"Keep\"", 1), .init("name=\"Twin\"", 2),
        .init("name=\"Other\"", 3), .init("name=\"Zero\"", 0),
    ])
private let oneMerged = StyleOutcome(unusedNames: 0, mergedNames: 1, removedSamples: 1)

/// `Twin` and its sample gone, its format on the sample with the number given (of the copy).
private func merged(_ old: StyleSheetText, to target: Int) -> StyleSheetText {
    var new = old.removing(names: [2], samples: [2])
    new.formats[2].sample = target
    return new
}

@Suite struct L2StyleMergeTests {
    @Test func theHonestMergePasses() async throws {
        #expect(try await differences(from: twins, to: merged(twins, to: 1), outcome: oneMerged) == [])
    }

    @Test func aHiddenNameGoesIntoAShownOne() async throws {
        var old = twins
        old.names[2]?.attributes += " hidden=\"1\""
        #expect(try await differences(from: old, to: merged(old, to: 1), outcome: oneMerged) == [])
    }

    struct Lie: Sendable, CustomTestStringConvertible {
        let testDescription: String
        var change: @Sendable (inout StyleSheetText) -> Void = { _ in }
        /// The sample the format of `Twin` is on in the copy.
        var target = 1
        var after: @Sendable (inout StyleSheetText) -> Void = { _ in }
        var extras: [StyleBookPart] = []
        var outcome = oneMerged
    }

    @Test(arguments: [
        Lie(testDescription: "onto a sample that looks different", target: 0),
        Lie(testDescription: "onto a sample without a name of the same look", target: 3),
        Lie(testDescription: "a format left its name, which stayed", after: { $0.formats[1].sample = 3 }),
        Lie(testDescription: "a shown name into a hidden one") { $0.names[1]?.attributes += " hidden=\"1\"" },
        Lie(testDescription: "not declared", outcome: StyleOutcome(unusedNames: 1, mergedNames: 0, removedSamples: 1)),
        Lie(
            testDescription: "a table holds the name",
            extras: [
                StyleBookPart(
                    "xl/tables/table2.xml", tableType,
                    "<table xmlns=\"\(sheetML)\" id=\"2\" name=\"U\" displayName=\"U\" ref=\"A1:A2\" "
                        + "dataCellStyle=\"Twin\"><tableColumns count=\"1\"><tableColumn id=\"1\" name=\"a\"/>"
                        + "</tableColumns></table>")
            ]),
        Lie(
            testDescription: "a macro sheet asks for the name of a style",
            extras: [
                StyleBookPart(
                    "xl/macrosheets/sheet1.xml", "application/vnd.ms-excel.macrosheet+xml",
                    "<macrosheet xmlns=\"\(sheetML)\"><f>Get.Cell(40,A1)</f></macrosheet>")
            ]),
        Lie(
            testDescription: "the same, in UTF-16",
            extras: [
                StyleBookPart(
                    "xl/macrosheets/sheet1.xml", "application/vnd.ms-excel.macrosheet+xml",
                    bytes: utf16("<macrosheet xmlns=\"\(sheetML)\"><f>GET.CELL(40,A1)</f></macrosheet>"))
            ]),
    ])
    func whatIsNotTheMergeIsRefused(lie: Lie) async throws {
        var old = twins
        lie.change(&old)
        var new = merged(old, to: lie.target)
        lie.after(&new)
        #expect(
            try await differences(from: old, to: new, extras: [table] + lie.extras, outcome: lie.outcome) == refused)
    }

    /// In any part that is markup, whatever it is called; Basic has a function of that name.
    @Test(arguments: [
        ("<worksheet><f>EVALUATE(A1)</f></worksheet>", true), ("<a><formula>1+get.cell (40,A1)</formula></a>", true),
        ("<a><f>VALUE(A1)</f></a>", false), ("<a>evaluate</a>", false), ("x = Evaluate(\"A1\")", false),
    ])
    func aFormulaThatMayAskForAStyle(text: String, isRefused: Bool) async throws {
        for bytes in [Array(text.utf8), utf16(text), utf16(text, bigEndian: true)] {
            let part = StyleBookPart("xl/odd/part.bin", "application/octet-stream", bytes: bytes)
            #expect(
                try await differences(from: twins, to: merged(twins, to: 1), extras: [table, part], outcome: oneMerged)
                    == (isRefused ? refused : []))
        }
    }

    private static let main = "xmlns=\"\(sheetML)\""

    /// The words are the same, the place tells a formula from a text; what hides a word does not matter.
    @Test(arguments: [
        ("<worksheet \(main)><c><f>#</f></c></worksheet>", true),
        ("<worksheet \(main)><c><v>#</v></c></worksheet>", false),
        ("<worksheet \(main)><c><is><t>#</t></is></c></worksheet>", false),
        ("<sst \(main)><si><t>#</t></si></sst>", false),
        ("<sst \(main)><si><r><t>#</t></r></si></sst>", false), ("<sst \(main)><si>#<t/></si></sst>", true),
        ("<x:sst xmlns:x=\"\(sheetML)\"><x:t>#</x:t></x:sst>", false), ("<a><t>#</t><v>#</v></a>", true),
        ("<sst \(main)><t>x</t><f>#</f></sst>", true), ("<sst \(main)><t a=\"#\"/></sst>", true),
        ("<worksheet \(main)><cfRule><formula>#</formula></cfRule></worksheet>", true),
        ("<worksheet \(main)><dataValidation><formula1>#</formula1></dataValidation></worksheet>", true),
        ("<workbook \(main)><definedName>#</definedName></workbook>", true),
    ])
    func thePlaceDecides(text: String, isRefused: Bool) async throws {
        for call in [
            "EVALUATE(A1)", "EVALUATE&#40;A1)", "EV&#65;LUATE(A1)", "EV&#x0041;LUATE &#10;(A1)",
            "evaluate<![CDATA[(A1)]]>",
            "G<![CDATA[ET.C]]>ELL(40,A1)", "EVAL<!-- x -->UATE(A1)", "EVALUATE<?x y?>(A1)",
        ] {
            if text.contains("\"#\""), call.contains("<") { continue }
            let text = text.replacing("#", with: call)
            for bytes in [Array(text.utf8), utf16(text)] {
                let part = StyleBookPart("xl/odd/part.xml", "application/xml", bytes: bytes)
                #expect(
                    try await differences(
                        from: twins, to: merged(twins, to: 1), extras: [table, part], outcome: oneMerged)
                        == (isRefused ? refused : []), "\(call)")
            }
        }
    }

    /// A macro may run what stands in a cell.
    @Test func aTextCountsWhereMacrosAre() async throws {
        let text = StyleBookPart(
            "xl/sharedStrings.xml", "application/xml", "<sst xmlns=\"\(sheetML)\"><t>How to evaluate(plan)</t></sst>")
        let sheet = StyleBookPart("xl/odd.xml", "application/xml", "<macrosheet xmlns=\"\(sheetML)\"/>")
        let project = StyleBookPart(
            "xl/odd.bin", "application/octet-stream", bytes: [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1, 0, 0])
        for (extras, expected) in [([text], []), ([sheet], []), ([sheet, text], refused), ([text, project], refused)] {
            #expect(
                try await differences(
                    from: twins, to: merged(twins, to: 1), extras: [table] + extras, outcome: oneMerged) == expected)
        }
    }

    /// Without its end nobody knows what a suspicious part says.
    @Test func aBrokenPartMayAsk() async throws {
        let part = StyleBookPart("xl/odd.xml", "application/xml", "<a xmlns=\"\(sheetML)\"><t>evaluate(</t>")
        #expect(
            try await differences(from: twins, to: merged(twins, to: 1), extras: [table, part], outcome: oneMerged)
                == refused)
    }

    @Test func moreNamesThanDeclaredAreRefused() async throws {
        let outcome = StyleOutcome(unusedNames: 0, mergedNames: 2, removedSamples: 1)
        #expect(
            try await differences(from: twins, to: merged(twins, to: 1), outcome: outcome)
                == [L2Difference(part: stylesPart, check: .counts)])
    }

    @Test func aNameOnTheSampleOfAllFormatsStays() async throws {
        var old = twins
        old.names[4] = .init("name=\"Zero\"", 0)
        var new = old
        new.names[4] = nil
        #expect(
            try await differences(
                from: old, to: new, outcome: StyleOutcome(unusedNames: 0, mergedNames: 1, removedSamples: 0))
                == refused)
    }

    /// Fonts of different numbers may be one font, and a format of one number one code.
    @Test func theLookIsOfWhatTheNumbersPointTo() async throws {
        var old = twins
        old.fonts =
            "<fonts count=\"3\"><font><sz val=\"11\"/></font><font><sz val=\"12\"/></font><font><sz val=\"12\"/></font></fonts>"
        old.samples[2] = sample(2)
        #expect(try await differences(from: old, to: merged(old, to: 1), outcome: oneMerged) == [])
        old.fonts =
            "<fonts count=\"3\"><font><sz val=\"11\"/></font><font><sz val=\"12\"/></font><font><sz val=\"13\"/></font></fonts>"
        #expect(try await differences(from: old, to: merged(old, to: 1), outcome: oneMerged) == refused)
    }
}

@Suite struct L2ManyNamesTests {
    /// Against the plain search, on few letters, where names begin, end and stand inside one another.
    @Test func itAgreesWithThePlainSearch() throws {
        var random = SystemRandomNumberGenerator()
        func word(_ length: ClosedRange<Int>, _ letters: String) -> String {
            String(
                (0..<Int.random(in: length, using: &random)).map { _ in letters.randomElement(using: &random) ?? "a" })
        }
        var hits = 0
        for round in 0..<20_000 {
            let letters = ["ab", "abяю", "a б😀"][round % 3]
            let names = (0..<Int.random(in: 1...12, using: &random)).map { _ in word(0...12, letters) }
            let text = word(0...40, letters)
            let bytes = Array(text.utf8)
            let isSaid = names.contains { name in
                let name = Array(name.utf8)
                return !name.isEmpty && name.count <= bytes.count
                    && (0...(bytes.count - name.count)).contains { bytes[$0..<($0 + name.count)].elementsEqual(name) }
            }
            var steps = 0
            #expect(try L2ManyNames(names)?.areSaid(in: text, steps: &steps) == isSaid, "\(names) | \(text)")
            hits += isSaid ? 1 : 0
        }
        #expect(hits > 2_000 && hits < 18_000)
    }

    /// Names that the text says almost to the end at every place: the steps go with the text alone.
    @Test func longNamesCostNoMoreThanShortOnes() throws {
        let text = String(repeating: "a", count: 200_000)
        func steps(_ names: [String]) throws -> Int {
            var steps = 0
            let search = try #require(L2ManyNames(names))
            #expect(try !search.areSaid(in: text, steps: &steps))
            return steps
        }
        let run = { String(repeating: "a", count: $0) }
        for names in [
            [run(1) + "b"], [run(8_000) + "b"], (1...1_000).map { run($0) + "b" },
            (0..<1_000).map { run(1_000) + "b\($0)" },
            (0..<1_000).map { run($0) + "b" + run(1_000 - $0) },
        ] {
            #expect(try steps(names) <= 4 * text.utf8.count)
        }
    }

    @Test func aLongTextCanBeLeft() async throws {
        let macros = L2StyleMacros(["b"])
        let text = String(repeating: "a", count: 100_000)
        let task = Task {
            while !Task.isCancelled { await Task.yield() }
            return Result { () throws(SheetFormError) in try macros.areSaid(in: text) }
        }
        task.cancel()
        #expect(await task.value == .failure(.cancelled))
    }

    /// Nobody knows then: the copy is refused.
    @Test func moreNamesThanCanBeLookedFor() throws {
        let names = (0..<3).map { String(repeating: "abc", count: L2ManyNames.maxBytes / 9 + 1) + "\($0)" }
        #expect(L2ManyNames(names) == nil)
        #expect(try L2StyleMacros(names).areSaid(in: ""))
        #expect(L2ManyNames([]) != nil)
    }
}
