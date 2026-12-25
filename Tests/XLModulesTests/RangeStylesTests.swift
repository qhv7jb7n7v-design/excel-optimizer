import Foundation
import Testing

@testable import XLCore
@testable import XLModules

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private struct Opened {
    let context: AnalysisContext
    let package: any ReadOnlyPackage

    init(_ url: URL) async throws {
        let gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
        context = try #require(gate.context)
        package = try #require(gate.package)
    }

    static func fixture(_ path: String) async throws -> Opened {
        try await Opened(Fixtures.url(path))
    }

    var sheet: PartName { PartName(rawValue: "/xl/worksheets/sheet1.xml") }
}

private let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
private let package = "http://schemas.openxmlformats.org/package/2006/relationships"
private let office = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"

private func styleSheet(_ body: String) throws -> RangeStyles {
    let xml = "<styleSheet xmlns=\"\(main)\">\(body)</styleSheet>"
    return try RangeStyles.read(MemoryByteSource(Array(xml.utf8)), limits: ReadLimits())
}

/// Fill 0, border 0 are empty; each `xf` of `cellXfs` is given whole.
private func styles(fills: [String] = [], borders: [String] = [], xfs: [String]) throws -> VisibleStyles {
    let fills = (["<fill><patternFill patternType=\"none\"/></fill>"] + fills).joined()
    let borders = (["<border><left/><right/><top/><bottom/><diagonal/></border>"] + borders).joined()
    return try styleSheet(
        "<fills>\(fills)</fills><borders>\(borders)</borders><cellXfs>\(xfs.joined())</cellXfs>"
    ).visible
}

private func xf(_ attributes: String = "", _ children: String = "") -> String {
    "<xf \(attributes)>\(children)</xf>"
}

/// `smallWorkbook` with relationships of the sheet and the parts they point at.
private func workbook(
    sheetRelationships: [(type: String, part: String)], parts: [PackagePart], rels: String? = nil
) -> [UInt8] {
    let entries = sheetRelationships.enumerated().map { index, relationship in
        "<Relationship Id=\"r\(index + 1)\" Type=\"\(relationship.type)\" Target=\"../\(relationship.part)\"/>"
    }
    let text = rels ?? "<Relationships xmlns=\"\(package)\">\(entries.joined())</Relationships>"
    return zip(smallWorkbook() + [PackagePart("xl/worksheets/_rels/sheet1.xml.rels", text)] + parts)
}

private func keepAreas(of bytes: [UInt8]) async throws -> KeepAreas {
    try await withFile(bytes, extension: "xlsx") { url in
        let opened = try await Opened(url)
        return try await KeepAreas.load(sheet: opened.sheet, from: opened.package, context: opened.context)
    }
}

@Suite struct RangeStylesTests {
    // MARK: fixtures against the reference prototypes

    /// `Styles` of range001_measure.py and `dxfs_of` of range003_measure.py give these partitions; -1 = unknown.
    private static let usual: [Int] = [0, 0, 0, 1, 2, 3, 4, 5, 0]
    private static let extended = usual + [-1, 0, -1]
    private static let aligned = usual + [6, 0, 0, 7, 8]
    private static let cellStyles: [String: [Int]] = [
        "RANGE-001/pos_fill_alignment.xlsx": aligned,
        "RANGE-002/neg_fill_alignment.xlsx": aligned,
        "RANGE-002/pos_alignment.xlsx": aligned,
        "RANGE-001/pos_style_extension.xlsx": extended,
        "RANGE-001/pos_reserved_fill_1_colour.xlsx": usual + [6],
        "RANGE-001/pos_pivot_button.xlsx": usual + [6],
        "RANGE-002/neg_pivot_button.xlsx": usual + [6],
        "RANGE-002/neg_reserved_fill_1_colour.xlsx": usual + [6],
        "RANGE-002/neg_style_extension.xlsx": extended,
        "RANGE-001/excel_cf_tail.xlsx": [0, 0],
        "RANGE-001/excel_merge_border_tail.xlsx": [0, 1, 2, 3, 4, 0, 5, 6, 7, 8, 0],
        "RANGE-001/excel_tail_after_delete.xlsx": [0, 0],
        "RANGE-001/excel_tail_column_format.xlsx": [0, 0],
        "RANGE-003/excel_cf_base.xlsx": [0],
        "RANGE-001/pos_data_and_form.xlsx": usual + [0, 0, 0, 0],
        "RANGE-001/pos_row_height.xlsx": usual + [0, 0, 0, 0],
        "RANGE-001/pos_row_lower_fonts.xlsx": usual + [0, 0, 0, 0],
        "RANGE-001/pos_no_sheet_format.xlsx": usual + [0, 0, 0, 0],
        "RANGE-001/pos_normal_font_larger.xlsx": usual + [0, 0, 0, 0],
        "RANGE-001/pos_normal_font_smaller.xlsx": usual + [0, 0, 0, 0],
        "RANGE-002/pos_no_sheet_format.xlsx": usual + [0, 0, 0, 0],
        "RANGE-001/pos_row_height_of_sheet.xlsx": usual + [0, 0, 0, 0],
        "RANGE-001/pos_row_height_last_cell.xlsx": usual + [0, 0, 0, 0],
        "RANGE-001/pos_no_data_row_height_of_sheet.xlsx": usual + [0, 0, 0, 0],
        "RANGE-001/pos_row_height_merged.xlsx": usual + [0, 0, 0, 0],
        "RANGE-001/pos_row_height_names.xlsx": usual + [0, 0, 0, 0],
        "RANGE-001/pos_row_height_alignment.xlsx": usual + [0, 0, 0, 0, 0, 0, 0, 0],
        "RANGE-002/neg_column_height.xlsx": usual + [0, 0, 0, 0],
        "RANGE-002/pos_row_height.xlsx": usual + [0, 0, 0, 0],
        "RANGE-002/pos_row_height_of_sheet.xlsx": usual + [0, 0, 0, 0],
    ]

    private static func formatClasses(_ fixture: String) -> [Int] {
        if fixture.hasSuffix("excel_cf_tail.xlsx") || fixture.hasSuffix("excel_cf_base.xlsx") { return [0] }
        return fixture.hasPrefix("RANGE-003/") ? [0, 0, 1] : []
    }

    @Test func classesAndFormatsOfTheFixturesEqualTheReference() async throws {
        var checked = 0
        for folder in ["RANGE-001", "RANGE-002", "RANGE-003"] {
            for url in try Fixtures.files(folder) where url.pathExtension != "xlsb" {
                let name = "\(folder)/\(url.lastPathComponent)"
                let opened = try await Opened(url)
                let read = try await RangeStyles.load(from: opened.package, context: opened.context)
                let classes = read.visible.classes.map { $0 == VisibleStyles.unknownClass ? -1 : Int($0) }
                #expect(classes == Self.cellStyles[name] ?? Self.usual, "\(name)")

                var numbers: [DifferentialFormats.Key: Int] = [:]
                let formats = read.formats.contents.indices.map { index in
                    let key = read.formats.key(dxfId: String(index))
                    let number = numbers[key] ?? numbers.count
                    numbers[key] = number
                    return number
                }
                #expect(formats == Self.formatClasses(name), "\(name)")
                checked += 1
            }
        }
        #expect(checked >= 80)
    }

    // MARK: visible keys

    @Test func whatAnEmptyCellShows() throws {
        let read = try styles(
            fills: [
                "<fill><patternFill patternType=\"gray125\"/></fill>",
                "<fill><patternFill><fgColor rgb=\"FFFF0000\"/></patternFill></fill>",
                "<fill><gradientFill><stop position=\"0\"><color theme=\"1\"/></stop></gradientFill></fill>",
                "<fill><patternFill patternType=\"none\"><fgColor theme=\"1\"/></patternFill></fill>",
                "<fill><patternFill/></fill>",
            ],
            borders: [
                "<border><left style=\"thin\"><color indexed=\"64\"/></left></border>",
                "<border><left style=\"none\"><color indexed=\"64\"/></left></border>",
                "<border diagonalUp=\"1\"><diagonal style=\"hair\"/></border>",
                "<border><left/><extLst><ext uri=\"u\"/></extLst></border>",  // not known: equal to itself only
            ],
            xfs: [
                xf("numFmtId=\"14\" fontId=\"3\""), xf("fillId=\"1\""), xf("fillId=\"2\""), xf("fillId=\"3\""),
                xf("fillId=\"4\""), xf("fillId=\"5\""), xf("borderId=\"1\""), xf("borderId=\"2\""),
                xf("borderId=\"3\""), xf("borderId=\"4\""),
                xf("", "<alignment horizontal=\"centerContinuous\"/>"), xf("", "<alignment horizontal=\"center\"/>"),
                xf("", "<protection locked=\"0\"/>"), xf("", "<protection hidden=\"1\"/>"),
                xf("", "<protection locked=\"true\" hidden=\"false\"/>"),
            ])
        #expect(read.classes == [0, 1, 2, 3, 0, 0, 4, 0, 5, 6, 7, 0, 8, 9, 0])
        #expect(read.whyKept(style: 1, insteadOf: 0) == .fill)
        #expect(read.whyKept(style: 6, insteadOf: 0) == .border)
        #expect(read.whyKept(style: 10, insteadOf: 0) == .alignment)
        #expect(read.whyKept(style: 12, insteadOf: 0) == .protection)
        #expect(read.whyKept(style: 0, insteadOf: 14) == nil)
        #expect(read.whyKept(style: 0, insteadOf: 99) == .unknownStyle)
        #expect(read.whyKept(style: 99, insteadOf: 99) == .unknownStyle)
    }

    // MARK: fonts

    /// The fonts are read once more by the check of the copy, with code of its own: both must tell the same ones
    /// apart.
    @Test func fontsThatHoldUpARow() throws {
        func fonts(_ fonts: [String], _ rest: String = "", listed: Bool = true) throws -> [StyleFont] {
            let list = listed ? "<fonts>\(fonts.map { "<font>\($0)</font>" }.joined())</fonts>" : ""
            let formats = (0..<max(fonts.count, 2)).map { "<xf fontId=\"\($0)\"/>" }.joined()
            let xml = "<styleSheet xmlns=\"\(main)\">\(list)<cellXfs>\(formats)</cellXfs>\(rest)</styleSheet>"
            let bytes = Array(xml.utf8)
            let read = try RangeStyles.read(MemoryByteSource(bytes), limits: ReadLimits()).visible.fonts
            let check = try L2Styles.read(MemoryByteSource(bytes), limits: ReadLimits())
            for (index, font) in read.enumerated() {
                #expect((font == .quiet || font.isLower) == (check.line(index) == 0), "\(index) \(rest)")
                // what a row without the base font is measured by
                let size = font == .quiet || font.face == 0 && !font.isLower ? check.baseSize : font.size
                #expect(check.baseSize(index) == (font.face == 0 && font.manner == 0 ? size : nil), "\(index) \(rest)")
                if font.isLower { #expect(!check.baseIsCertain || font.size < check.baseSize ?? 0, "\(index) \(rest)") }
                #expect((font == .unknown) == (check.line(index) < 0), "\(index) \(rest)")
                for other in read.indices where font != .unknown && !(font.isLower || read[other].isLower) {
                    #expect((font == read[other]) == (check.line(index) == check.line(other)), "\(index), \(other)")
                }
            }
            return read
        }
        func font(_ size: String, _ name: String = "A", _ more: String = "") -> String {
            "\(more)<sz val=\"\(size)\"/><name val=\"\(name)\"/>"
        }
        let read = try fonts([
            font("11"), font("8"),
            font("11.0", "A", "<color theme=\"1\"/><strike/><u/><b val=\"0\"/>"),
            font("12"), font("11", "B"), font("11", "A", "<b/>"), font("11", "A", "<b val=\"true\"/><i val=\"0\"/>"),
            font("11", "A", "<i/>"), font("11", "A", "<u val=\"singleAccounting\"/>"),
            font("11", "A", "<vertAlign val=\"superscript\"/>"), "<name val=\"A\"/>", font("11", "A", "<any/>"),
            font("11", "A", "<b/><b/>"), font("11", "A", "<b val=\"x\"/>"), font("x"), font("-1"),
            font("11", "A", "<x:b xmlns:x=\"u\"/>"), font("12.5"),
            font("11", "A", "<scheme val=\"minor\"/>"), font("11", "A", "<scheme/>"),
            font("11", String(repeating: "n", count: 255)), font("11", String(repeating: "n", count: 256)),
            font("10.991"), font("12.495"), font("12.499"),
        ])
        // the font of the theme may take the place of the name
        #expect(read[18] != .quiet && read[19] != .quiet && read[18] != read[19])
        #expect(read[20] != .unknown && read[21] == .unknown)
        #expect(read[22] == .quiet && read[1] == .lower(800) && read[23] == read[24] && read[23] == read[17])
        #expect(read[0] == .quiet && read[2] == .quiet)
        #expect(read[3].size == 1200 && read[3].face == read[17].face && read[17].size == 1250)
        #expect(read[5] == read[6])
        #expect(Set([read[3], read[4], read[5], read[7], read[8], read[9], read[10]].map(\.face)).count == 7)
        #expect(read[11..<17].allSatisfy { $0 == .unknown })

        // the font of cellXfs[0] and the one of the Normal style: only what is no larger than both raises nothing, and
        // none is the base font for sure
        let three = [font("11"), font("20"), font("8", "B")]
        func normal(_ styles: String, _ records: String = "<xf fontId=\"0\"/><xf fontId=\"1\"/>") -> String {
            "<cellStyleXfs>\(records)</cellStyleXfs><cellStyles>\(styles)</cellStyles>"
        }
        let second = "<cellStyle name=\"n\" xfId=\"1\" builtinId=\"0\"/>"
        let different = try fonts(three + [font("6")], normal(second))
        #expect(different[0] == .lower(1100) && different[3] == .lower(600))
        #expect(different[1] == StyleFont(face: 0, size: 2000) && different[2].face != 0)
        #expect(try fonts([font("20"), font("11")], normal(second)) == [StyleFont(face: 0, size: 2000), .lower(1100)])
        let otherName = try fonts([font("11"), font("11", "B"), font("8")], normal(second))
        #expect(otherName.allSatisfy { !$0.isLower && $0 != .quiet && $0 != .unknown } && Set(otherName).count == 3)
        #expect(try fonts(three, normal("<cellStyle name=\"n\" xfId=\"1\" builtinId=\"3\"/>"))[1] != .quiet)
        // named twice for one sample; a sample that names no font has the first; no style of number 0
        #expect(try fonts(three + [font("6")], normal(second + second)) == different)
        #expect(try fonts(three, normal(second, "<xf/><xf numFmtId=\"1\"/>")) == fonts(three))
        #expect(try fonts(three, normal("<cellStyle name=\"n\" xfId=\"1\"/>")) == fonts(three))
        // which one it is cannot be told: no font raises nothing for certain
        for styles in [
            normal(second + "<cellStyle name=\"m\" xfId=\"0\" builtinId=\"0\"/>"),
            normal("<cellStyle name=\"n\" xfId=\"7\" builtinId=\"0\"/>"), normal(second, "<xf fontId=\"9\"/>"),
        ] {
            #expect(try fonts(three, styles).allSatisfy { $0 != .quiet && $0 != .unknown }, "\(styles)")
        }
        // a list written twice: nobody knows which one counts, and the check of the copy tells no font from another
        let lists = normal(second)
        for list in [lists + "<cellStyles/>", lists + "<cellStyleXfs/>", lists + lists, lists + "<fonts/>"] {
            #expect(try fonts(three, list).allSatisfy { $0 == .unknown }, "\(list)")
        }
        #expect(try fonts([], listed: false) == [.quiet, .unknown])
    }

    /// `ST_HorizontalAlignment`: two values take the text of a cell on over empty ones, each in its own way.
    @Test func horizontalAlignment() throws {
        let values = [
            "general", "left", "center", "right", "justify", "distributed", "centerContinuous", "fill", "fill", "wide",
            "",
        ]
        let read = try styles(xfs: [xf()] + values.map { xf("", "<alignment horizontal=\"\($0)\"/>") })
        let unknown = VisibleStyles.unknownClass
        #expect(read.classes == [0, 0, 0, 0, 0, 0, 0, 1, 2, 2, unknown, unknown])
        #expect(read.whyKept(style: 8, insteadOf: 0) == .alignment)
        #expect(read.whyKept(style: 8, insteadOf: 7) == .alignment)
        #expect(read.whyKept(style: 8, insteadOf: 9) == nil)
        // `applyAlignment` is not asked, as for the other parts of an `xf`
        let applied = try styles(xfs: [xf(), xf("applyAlignment=\"0\"", "<alignment horizontal=\"fill\"/>")])
        #expect(applied.classes == [0, 1])
    }

    /// The other attributes of an alignment say how a cell shows its own text: nothing on an empty cell.
    @Test(arguments: [
        "vertical=\"top\"", "wrapText=\"1\"", "indent=\"3\"", "relativeIndent=\"1\"", "justifyLastLine=\"1\"",
        "shrinkToFit=\"1\"", "readingOrder=\"2\"", "textRotation=\"45\"", "textRotation=\"255\"",
    ])
    func alignmentOfTheOwnText(attribute: String) throws {
        #expect(try styles(xfs: [xf(), xf("", "<alignment \(attribute)/>")]).classes == [0, 0])
    }

    /// Rotation slants the sides and the fill of a cell.
    @Test func rotationCountsWithABorderOrAFill() throws {
        let read = try styles(
            fills: ["<fill><patternFill patternType=\"solid\"/></fill>"],
            borders: ["<border><left style=\"thin\"/></border>"],
            xfs: ["fillId=\"1\"", "borderId=\"1\""].flatMap { visible in
                ["", "0", "45", "45", "90"].map {
                    xf(visible, $0.isEmpty ? "" : "<alignment textRotation=\"\($0)\"/>")
                }
            } + [xf("", "<alignment textRotation=\"up\"/>")])
        #expect(read.classes == [0, 0, 1, 1, 2, 3, 3, 4, 4, 5, VisibleStyles.unknownClass])
        #expect(read.whyKept(style: 2, insteadOf: 0) == .alignment)
    }

    @Test(arguments: [
        "fillId=\"9\"", "fillId=\"-1\"", "fillId=\"x\"", "borderId=\"1\"",
    ])
    func anIdThatNamesNothingIsUnknown(attributes: String) throws {
        let read = try styles(xfs: [xf(), xf(attributes)])
        #expect(read.classes == [0, VisibleStyles.unknownClass])
    }

    @Test(arguments: [
        "<extLst/>", "<extLst><ext uri=\"u\"/></extLst>", "<alignment new=\"1\"/>", "<alignment><extLst/></alignment>",
        "<protection new=\"1\"/>", "<v:any xmlns:v=\"urn:any\"/>", "text", "<protection locked=\"no\"/>",
        "<protection/><protection locked=\"0\"/>", "<quotePrefix/>",
        "<mc:AlternateContent xmlns:mc=\"http://schemas.openxmlformats.org/markup-compatibility/2006\"/>",
    ])
    func somethingUnknownInAnXfIsUnknown(child: String) throws {
        let read = try styles(xfs: [xf(), xf("", child)])
        #expect(read.classes == [0, VisibleStyles.unknownClass])
    }

    /// Fills 0 and 1 are Excel's own: nothing and `gray125` ([MS-OI29500], 18.8.21 b). With other contents each is
    /// visible and equal to its number only, whatever the text; with the usual ones they are fills like the others.
    @Test func reservedFills() throws {
        func classes(_ first: String, _ second: String, _ third: String) throws -> [UInt32] {
            try styleSheet(
                "<fills>\([first, second, third].map { "<fill>\($0)</fill>" }.joined())</fills><borders><border/></borders>"
                    + "<cellXfs>\((0...2).map { xf("fillId=\"\($0)\"") }.joined())\(xf("fillId=\"0\" numFmtId=\"14\""))</cellXfs>"
            ).visible.classes
        }
        let none = "<patternFill patternType=\"none\"/>"
        let gray = "<patternFill patternType=\"gray125\"/>"
        let red = "<patternFill patternType=\"gray125\"><fgColor rgb=\"FFFF0000\"/></patternFill>"
        let yellow = "<patternFill patternType=\"solid\"><fgColor rgb=\"FFFFFF00\"/></patternFill>"
        #expect(try classes(none, gray, gray) == [0, 1, 1, 0])
        #expect(try classes(none, gray, none) == [0, 1, 0, 0])
        for usual in ["", "<patternFill/>", "<patternFill patternType=\"none\"><fgColor theme=\"1\"/></patternFill>"] {
            #expect(try classes(usual, gray, none) == [0, 1, 0, 0], "\(usual)")
        }
        // the same text under another number is another fill
        #expect(try classes(yellow, gray, yellow) == [0, 1, 2, 0])
        #expect(try classes(yellow, yellow, yellow) == [0, 1, 2, 0])
        for unusual in [none, "", "<patternFill/>", red, yellow, gray + gray, "<gradientFill/>"] {
            #expect(try classes(none, unusual, unusual)[1] == 1, "\(unusual)")
            #expect(try classes(none, unusual, unusual)[2] != 1, "\(unusual)")
        }
    }

    /// `pivotButton` belongs to how a cell is drawn (§18.8.45).
    @Test func pivotButton() throws {
        let read = try styles(
            xfs: ["", "0", "false", "1", "true", "yes"].map { xf($0.isEmpty ? "" : "pivotButton=\"\($0)\"") })
        #expect(read.classes == [0, 0, 0, 1, 1, VisibleStyles.unknownClass])
        #expect(read.whyKept(style: 3, insteadOf: 0) == .pivot)
        #expect(read.whyKept(style: 0, insteadOf: 4) == .pivot)
    }

    /// Where the report filters stand ([MS-OI29500], 18.10.1.49 b), in the module and in L2, which has code of its own:
    /// if they differed, a copy would be refused. The table is at E10:F12.
    @Test(
        arguments: [
            ("", 0, nil), ("rowPageCount=\"0\" colPageCount=\"0\"", 0, nil),
            ("rowPageCount=\"1\" colPageCount=\"1\"", 1, "E8:G9"),
            ("rowPageCount=\"2\" colPageCount=\"1\"", 2, "E7:G9"),
            ("rowPageCount=\"1\" colPageCount=\"2\"", 2, "E8:J9"),
            ("rowPageCount=\"2\" colPageCount=\"2\"", 3, "E7:J9"),
            ("rowPageCount=\"1\" colPageCount=\"1\"", 0, "E8:G9"),
            ("rowPageCount=\"99\" colPageCount=\"9999\"", 1, "E1:XFD9"),
            // the counts do not tell: everything above the table
            ("", 1, "A1:XFD9"), ("rowPageCount=\"1\" colPageCount=\"1\"", 2, "A1:XFD9"),
            ("rowPageCount=\"1\"", 1, "A1:XFD9"),
            ("rowPageCount=\"1\"", 0, "A1:XFD9"), ("rowPageCount=\"x\" colPageCount=\"1\"", 1, "A1:XFD9"),
            ("rowPageCount=\"9999999999\" colPageCount=\"1\"", 1, "A1:XFD9"),
        ] as [(String, Int, String?)])
    func reportFilters(counts: String, fields: Int, expected: String?) async throws {
        func bytes(_ reference: String) -> [UInt8] {
            let pages = String(repeating: "<pageField fld=\"0\"/>", count: fields)
            let pivot =
                "<pivotTableDefinition xmlns=\"\(main)\"><location ref=\"\(reference)\" \(counts)/>"
                + "<pageFields>\(pages)</pageFields></pivotTableDefinition>"
            return workbook(
                sheetRelationships: [("\(office)/pivotTable", "pivotTables/pivotTable1.xml")],
                parts: [PackagePart("xl/pivotTables/pivotTable1.xml", pivot)])
        }
        for reference in ["E10:F12", "E1:F3"] {
            let found = try await withFile(bytes(reference), extension: "xlsx") { url in
                let opened = try await Opened(url)
                let module = try await KeepAreas.load(
                    sheet: opened.sheet, from: opened.package, context: opened.context)
                let check = try L2Areas.related(
                    to: opened.sheet, graph: opened.context.graph, package: opened.package, limits: ReadLimits())
                #expect(module.areas.allSatisfy { $0.reason == .pivot })
                #expect(module.areas.map(\.area) == check.areas.sorted())
                return module.areas.map(\.area.reference)
            }
            // nothing is above the first row
            let filters = reference == "E1:F3" ? nil : expected
            #expect(Set(found) == Set([reference] + (filters.map { [$0] } ?? [])), "\(reference)")
        }
    }

    /// НФТ-3: an attribute nobody knows. The ones of the standard are ordinary, whatever they say.
    @Test func attributesOfAnXf() throws {
        let unknown = VisibleStyles.unknownClass
        let applied = ["NumberFormat", "Font", "Fill", "Border", "Alignment", "Protection"]
        let ordinary =
            applied.map { "apply\($0)=\"1\"" } + [
                "quotePrefix=\"1\"", "pivotButton=\"0\"", "xfId=\"3\"", "xmlns:v=\"urn:any\"",
            ]
        #expect(try styles(xfs: [xf()] + ordinary.map { xf($0) }).classes == [0] + ordinary.map { _ in 0 })
        #expect(
            try styles(xfs: [xf(), xf("new=\"1\""), xf("xmlns:v=\"urn:any\" v:fillId=\"0\"")]).classes == [
                0, unknown, unknown,
            ])
    }

    /// The same inside a fill or a border: visible, and equal to itself only.
    @Test(arguments: [
        ("<fill new=\"1\"/>", ""), ("<fill><patternFill patternType=\"none\" new=\"1\"/></fill>", ""),
        ("<fill><patternFill patternType=\"none\"><bgColor new=\"1\"/></patternFill></fill>", ""),
        ("<fill><patternFill patternType=\"none\"/><extLst/></fill>", ""), ("", "<border new=\"1\"/>"),
        ("", "<border><left new=\"1\"/></border>"), ("", "<border><left><color new=\"1\"/></left></border>"),
        ("", "<border><extLst/></border>"), ("", "<border><fill/></border>"),
    ])
    func unknownPartsOfAFillOrBorder(fill: String, border: String) throws {
        let id = fill.isEmpty ? "borderId" : "fillId"
        let read = try styles(
            fills: fill.isEmpty ? [] : [fill, fill], borders: border.isEmpty ? [] : [border, border],
            xfs: [xf(), xf("\(id)=\"1\""), xf("\(id)=\"2\""), xf("\(id)=\"1\"")])
        #expect(read.classes == [0, 1, 2, 1])
    }

    @Test func unknownContentOfAFillOrBorderIsVisibleAndEqualToItselfOnly() throws {
        let fill = "<fill><patternFill patternType=\"none\"><glow/></patternFill></fill>"
        let border = "<border><glow/></border>"
        let read = try styles(
            fills: [fill, fill], borders: [border],
            xfs: [xf(), xf("fillId=\"1\""), xf("fillId=\"2\""), xf("fillId=\"1\""), xf("borderId=\"1\"")])
        #expect(read.classes == [0, 1, 2, 1, 3])
    }

    @Test func aCollectionThatCannotBeCountedMakesEveryStyleUnknown() throws {
        let mc = "http://schemas.openxmlformats.org/markup-compatibility/2006"
        let wrapped = try styleSheet(
            "<mc:AlternateContent xmlns:mc=\"\(mc)\"><mc:Fallback><fills><fill/></fills></mc:Fallback>"
                + "</mc:AlternateContent><borders><border/></borders><cellXfs><xf/></cellXfs>")
        #expect(wrapped.visible.classes == [VisibleStyles.unknownClass])
        let stranger = try styleSheet(
            "<fills><fill/></fills><borders><border/></borders><cellXfs><xf/><other/><xf/></cellXfs>")
        #expect(stranger.visible.classes == [VisibleStyles.unknownClass])
        let twice = try styleSheet("<fills><fill/></fills><fills><fill/></fills><cellXfs><xf/></cellXfs>")
        #expect(twice.visible.classes == [VisibleStyles.unknownClass])
    }

    @Test func noCellXfsIsTheDefaultFormat() throws {
        let read = try styleSheet("<fills><fill/></fills>")
        #expect(read.visible.classes == [0])
        #expect(read.visible.key(0) == .plain)
        #expect(read.visible.key(1) == nil)
        #expect(throws: PartReadError.self) {
            try RangeStyles.read(MemoryByteSource(Array("<a/>".utf8)), limits: ReadLimits())
        }
    }

    @Test func prefixesAndStrictNamespaceReadTheSame() throws {
        let xml =
            "<x:styleSheet xmlns:x=\"http://purl.oclc.org/ooxml/spreadsheetml/main\"><x:fills><x:fill/>"
            + "<x:fill><x:patternFill patternType=\"solid\"/></x:fill></x:fills><x:borders><x:border/>"
            + "</x:borders><x:cellXfs><x:xf/><x:xf fillId='1'/></x:cellXfs></x:styleSheet>"
        let read = try RangeStyles.read(MemoryByteSource(Array(xml.utf8)), limits: ReadLimits())
        #expect(read.visible.classes == [0, 1])
    }

    // MARK: dxf

    @Test func formatsCompareByContent() throws {
        let red = "<dxf><font><b/><color rgb=\"FF9C0006\"/></font></dxf>"
        let read = try styleSheet(
            "<dxfs>\(red)<dxf><font><color rgb=\"FF000000\"/></font></dxf>\(red)"
                + "<dxf><numFmt formatCode=\"0.00\" numFmtId=\"2\"/></dxf>"
                + "<dxf><numFmt numFmtId=\"2\" formatCode=\"0.00\"/></dxf>"
                + "<dxf><glow strength=\"1\"/></dxf><dxf><glow strength=\"2\"/></dxf></dxfs>"
        ).formats
        #expect(read.key(dxfId: "0") == read.key(dxfId: "2"))
        #expect(read.key(dxfId: "0") != read.key(dxfId: "1"))
        #expect(read.key(dxfId: "3") == read.key(dxfId: "4"))
        #expect(read.key(dxfId: "5") != read.key(dxfId: "6"))
        #expect(read.key(dxfId: "5") == .index("5"))
        #expect(read.key(dxfId: "7") == .index("7"))
        #expect(read.key(dxfId: "x") == .index("x"))
    }

    // MARK: protected areas

    @Test func tablesAndCommentsProtectTheirCells() async throws {
        let opened = try await Opened.fixture("RANGE-001/pos_protected_regions.xlsx")
        let found = try await KeepAreas.load(sheet: opened.sheet, from: opened.package, context: opened.context)
        #expect(
            found.areas == [
                KeepArea(area: CellArea(firstRow: 4, firstColumn: 5, lastRow: 4, lastColumn: 5), reason: .comment),
                KeepArea(area: CellArea(firstRow: 4, firstColumn: 7, lastRow: 5, lastColumn: 7), reason: .table),
            ])
        #expect(!found.pivotPrioritiesUnknown && !found.tableFormulasUnknown)
        #expect(await opened.context.memo.isLimitExceeded == false)
    }

    /// The type of the relationship says nothing, and the root of the part is past our limit: it may be a table.
    @Test(arguments: [(10, "A1:B9"), (2_000, nil)] as [(Int, String?)])
    func aPartWeStoppedReadingMayBeATable(attributes: Int, area: String?) async throws {
        let more = (0..<attributes).map { " a\($0)=\"1\"" }.joined()
        let bytes = workbook(
            sheetRelationships: [("urn:other", "other.xml")],
            parts: [PackagePart("xl/other.xml", "<table xmlns=\"\(main)\" ref=\"A1:B9\"\(more)/>")])
        try await withFile(bytes, extension: "xlsx") { url in
            let opened = try await Opened(url)
            let found = try await KeepAreas.load(sheet: opened.sheet, from: opened.package, context: opened.context)
            #expect(Set(found.areas.map(\.area.reference)) == [area ?? KeepAreas.wholeSheet.reference])
            #expect(found.pivotPrioritiesUnknown == (area == nil))
            func check() throws -> L2Related {
                try L2Areas.related(
                    to: opened.sheet, graph: opened.context.graph, package: opened.package, limits: ReadLimits())
            }
            if let area {
                #expect(try check().areas.map(\.reference) == [area])
            } else {
                #expect(throws: PartReadError.limitExceeded(.tag)) { try check() }
            }
        }
    }

    @Test func pivotsThreadedCommentsAndTableFormulas() async throws {
        let pivot =
            "<pivotTableDefinition xmlns=\"\(main)\"><location ref=\"C3:E9\" firstHeaderRow=\"1\"/>"
            + "<conditionalFormats><conditionalFormat priority=\"4\"/></conditionalFormats></pivotTableDefinition>"
        let threaded =
            "<ThreadedComments xmlns=\"http://schemas.microsoft.com/office/spreadsheetml/2018/threadedcomments\">"
            + "<threadedComment ref=\"B12\"><text>t</text></threadedComment></ThreadedComments>"
        let table =
            "<table xmlns=\"\(main)\" ref=\"$A$1:B2\"><tableColumns><tableColumn><calculatedColumnFormula>"
            + "CELL(\"format\",A1)</calculatedColumnFormula><totalsRowFormula>SUM(A1)</totalsRowFormula>"
            + "</tableColumn></tableColumns></table>"
        let found = try await keepAreas(
            of: workbook(
                sheetRelationships: [
                    ("\(office)/pivotTable", "pivotTables/pivotTable1.xml"),
                    (
                        "http://schemas.microsoft.com/office/2017/10/relationships/threadedComment",
                        "threadedComments/t.xml"
                    ),
                    ("\(office)/table", "tables/table1.xml"),
                ],
                parts: [
                    PackagePart("xl/pivotTables/pivotTable1.xml", pivot),
                    PackagePart("xl/threadedComments/t.xml", threaded),
                    PackagePart("xl/tables/table1.xml", table),
                ]))
        #expect(found.areas.map(\.reason) == [.table, .pivot, .comment])
        #expect(found.areas[1].area == CellArea(firstRow: 3, firstColumn: 3, lastRow: 9, lastColumn: 5))
        #expect(found.pivotPriorities == [4])
        #expect(!found.pivotPrioritiesUnknown)
        #expect(found.tableFormulas == ["CELL(\"format\",A1)"])
    }

    @Test(arguments: ["<pivotTableDefinition xmlns=\"\(main)\"/>", "<pivotTableDefinition", ""])
    func aPivotTableThatCannotBeReadProtectsTheWholeSheet(text: String) async throws {
        let parts = text.isEmpty ? [] : [PackagePart("xl/pivotTables/pivotTable1.xml", text)]  // or is missing
        let found = try await keepAreas(
            of: workbook(
                sheetRelationships: [("\(office)/pivotTable", "pivotTables/pivotTable1.xml")], parts: parts))
        #expect(found.areas == [KeepArea(area: KeepAreas.wholeSheet, reason: .pivot)])
        #expect(found.pivotPrioritiesUnknown)
    }

    @Test func unreadableRelationshipsProtectTheWholeSheet() async throws {
        let found = try await keepAreas(of: workbook(sheetRelationships: [], parts: [], rels: "<Relationships"))
        #expect(Set(found.areas.map(\.reason)) == [.table, .pivot, .comment])
        #expect(found.areas.allSatisfy { $0.area == KeepAreas.wholeSheet })
        #expect(found.pivotPrioritiesUnknown && found.tableFormulasUnknown)
    }

    @Test func referencesOfRanges() {
        let area = { (r1: Int, c1: Int, r2: Int, c2: Int) in
            CellArea(firstRow: r1, firstColumn: c1, lastRow: r2, lastColumn: c2)
        }
        #expect(KeepAreas.area("B3") == area(3, 2, 3, 2))
        #expect(KeepAreas.area("$B$9:a1") == area(1, 1, 9, 2))
        #expect(KeepAreas.area("D:B") == area(1, 2, 1_048_576, 4))
        #expect(KeepAreas.area("5:7") == area(5, 1, 7, 16_384))
        #expect(KeepAreas.area("XFD1048576") == area(1_048_576, 16_384, 1_048_576, 16_384))
        for bad in ["", "A", "5", "XFE1", "A0", "A1048577", "A1:B", "A1:", "A1:B2:C3", "Sheet1!A1", "AAAA1", "#REF!"] {
            #expect(KeepAreas.area(bad) == nil, "\(bad)")
        }
    }

    // MARK: names of the workbook

    private func names(_ fixture: String) async throws -> WorkbookNames {
        let opened = try await Opened.fixture("RANGE-001/\(fixture)")
        return try await WorkbookNames.load(from: opened.package, context: opened.context)
    }

    @Test func aNameOfTheSheetComesBeforeTheOneOfTheWorkbook() async throws {
        let found = try await names("pos_cell_reference_forms.xlsx")
        let first = PartName(rawValue: "/xl/worksheets/sheet1.xml")
        let second = PartName(rawValue: "/xl/worksheets/sheet2.xml")
        #expect(found.localSheetId(of: second) == 1)
        #expect(found.part(ofSheet: "SHEET2") == second)
        #expect(found.part(ofSheet: "Sheet3") == nil)
        #expect(found.lookup("ONE", localSheetId: found.localSheetId(of: first)) == .found("Sheet2!$B$3"))
        #expect(found.lookup("one", localSheetId: 1) == .found("Sheet2!$C$3"))
        #expect(found.lookup("two", localSheetId: nil) == .missing)
        #expect(!found.usesXLM)
        #expect(found.formulas.isEmpty)
    }

    /// The bytes are searched in either case; no letter of another script stands for one of these words.
    @Test func textsThatMayReadFormatting() {
        for text in [
            "CELL(\"color\",A1)", "cElL(1)", "Я+Cell(1)", "GET.CELL(38,A1)", "gEt.DOCUMENT(1)", "CELL\u{301}(1)",
        ] {
            #expect(WorkbookNames.mayReadFormatting(text), "\(text)")
        }
        for text in ["", "CEL", "C ELL(1)", "GET(1)", "ЯЧЕЙКА(1)", "СELL(1)", "CE\u{212A}L(1)", "GE\u{130}T."] {
            #expect(!WorkbookNames.mayReadFormatting(text), "\(text)")
        }
    }

    @Test func xlmBlocks() async throws {
        #expect(try await names("neg_get_cell_name.xlsx").usesXLM)
        #expect(try await names("neg_macro_sheet.xlsx").usesXLM)
        #expect(try await names("neg_cell_relative_name.xlsx").usesXLM == false)
    }

    @Test func doubtfulNamesAreNotGuessed() throws {
        let xml =
            "<workbook xmlns=\"\(main)\"><definedNames><definedName name=\"a\">S!$A$1</definedName>"
            + "<definedName name=\"A\">S!$A$2</definedName><definedName name=\"b\" localSheetId=\"x\">S!$A$1"
            + "</definedName><definedName name=\"f\">CELL(\"format\",S!$A$1)</definedName>"
            + "<definedName name=\"m\" xlm=\"1\">1</definedName></definedNames></workbook>"
        let found = try WorkbookNames.read(
            MemoryByteSource(Array(xml.utf8)),
            sheets: SheetDirectory(source: .workbookXML, orderKnown: true, entries: []), limits: ReadLimits())
        #expect(found.lookup("a", localSheetId: nil) == .ambiguous)
        #expect(found.lookup("b", localSheetId: nil) == .ambiguous)
        #expect(found.formulas == ["CELL(\"format\",S!$A$1)"])
        #expect(found.usesXLM)
    }

    @Test(arguments: [
        ("GET.CELL(7,A1)", true), ("evaluate (A1)", true), ("\"GET.CELL(\"", true), ("MYGET.CELL(1)", false),
        ("Budget.Total", false), ("EVALUATE", false),
    ])
    func xlmFunctions(body: String, isXLM: Bool) throws {
        let escaped = body.replacingOccurrences(of: "\"", with: "&quot;")
        let xml =
            "<workbook xmlns=\"\(main)\"><definedNames><definedName name=\"n\">\(escaped)</definedName>"
            + "</definedNames></workbook>"
        let found = try WorkbookNames.read(
            MemoryByteSource(Array(xml.utf8)),
            sheets: SheetDirectory(source: .workbookXML, orderKnown: true, entries: []), limits: ReadLimits())
        #expect(found.usesXLM == isXLM)
    }
}
