import Testing

@testable import XLCore
@testable import XLPackage

/// A small workbook, a list of fixes and a copy that agree with each other: only the rules can tell that the module is
/// wrong. One test for every line of the table in design 7.1, section 5.
private struct Case {
    typealias Change = (part: String, old: String, new: String)

    static let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
    private static let office = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
    private static let package = "http://schemas.openxmlformats.org/package/2006"

    static let book = "xl/workbook.xml"
    static let links = "xl/_rels/workbook.xml.rels"
    static let types = "[Content_Types].xml"
    static let sheet = "xl/worksheets/sheet1.xml"
    static let second = "xl/worksheets/sheet2.xml"
    static let styles = "xl/styles.xml"
    static let strings = "xl/sharedStrings.xml"
    static let drawing = "xl/drawings/drawing1.xml"
    static let table = "xl/tables/table1.xml"
    static let chain = "xl/calcChain.xml"

    static func link(_ id: String, _ kind: String, _ target: String) -> String {
        "<Relationship Id=\"\(id)\" Type=\"\(office)/\(kind)\" Target=\"\(target)\"/>"
    }

    static func override(_ part: String, _ kind: String) -> String {
        "<Override PartName=\"/\(part)\" ContentType=\"application/vnd.openxmlformats-officedocument.\(kind)+xml\"/>"
    }

    /// `rows`: `sheetData` of the first sheet; `after`: what follows it.
    static func parts(
        rows: String = "", after: String = "", names: String = "", sheets: String? = nil, styles: String = "",
        strings: String = "<si><t>one</t></si>", more: [PackagePart] = [], links: String = "", types: String = "",
        calculation: String = "<calcPr calcId=\"191029\"/>"
    ) -> [PackagePart] {
        let sheets =
            sheets
            ?? "<sheet name=\"Data\" sheetId=\"1\" r:id=\"rId1\"/><sheet name=\"Second\" sheetId=\"2\" r:id=\"rId2\"/>"
        return [
            PackagePart(
                Case.types,
                "<Types xmlns=\"\(package)/content-types\"><Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/><Default Extension=\"xml\" ContentType=\"application/xml\"/>"
                    + override("xl/workbook.xml", "spreadsheetml.sheet.main")
                    + override(sheet, "spreadsheetml.worksheet")
                    + override(second, "spreadsheetml.worksheet") + types + "</Types>"),
            PackagePart(
                "_rels/.rels",
                "<Relationships xmlns=\"\(package)/relationships\">" + link("rId1", "officeDocument", "xl/workbook.xml")
                    + "</Relationships>"),
            PackagePart(
                book,
                "<workbook xmlns=\"\(main)\" xmlns:r=\"\(office)\"><sheets>\(sheets)</sheets>\(names)\(calculation)</workbook>"
            ),
            PackagePart(
                Case.links,
                "<Relationships xmlns=\"\(package)/relationships\">"
                    + link("rId1", "worksheet", "worksheets/sheet1.xml")
                    + link("rId2", "worksheet", "worksheets/sheet2.xml") + link("rId3", "styles", "styles.xml")
                    + link("rId4", "sharedStrings", "sharedStrings.xml") + links + "</Relationships>"),
            PackagePart(
                sheet,
                "<worksheet xmlns=\"\(main)\" xmlns:r=\"\(office)\"><sheetData>\(rows)</sheetData>\(after)</worksheet>"),
            PackagePart(second, "<worksheet xmlns=\"\(main)\"><sheetData/></worksheet>"),
            PackagePart(Case.styles, "<styleSheet xmlns=\"\(main)\">\(styles)</styleSheet>"),
            PackagePart(Case.strings, "<sst xmlns=\"\(main)\">\(strings)</sst>"),
        ] + more
    }

    static func check(
        _ parts: [PackagePart], _ fixes: [ContentFix], _ changes: [Change], removed: Set<String> = []
    ) async throws -> [ContentL2Failure.Reason] {
        var copy = parts.filter { !removed.contains($0.name) }
        for change in changes {
            let index = try #require(copy.firstIndex { $0.name == change.part })
            let text = String(decoding: copy[index].data, as: UTF8.self)
            try #require(text.contains(change.old), "\(change.old)")
            copy[index].data = Array(text.replacing(change.old, with: change.new).utf8)
        }
        let books = try PairFiles.books(parts, copy)
        let report = try await ContentL2.check(try await withTrueLines(fixes, in: books), in: books)
        return report.failures.map(\.reason)
    }

    /// A text in a formula of the first sheet says the old name of a sheet, and the person knows.
    private static let told = ContentMention(kind: .formulaText, part: PartName(zipEntryName: sheet), count: 1)

    static func fix(
        _ kind: FixKind, _ loss: ContentLoss, recalculates: Bool = false, before: String? = nil, after: String? = nil,
        ordinal: Int = 1, _ edits: ContentEdit...
    ) -> ContentFix {
        ContentFix(
            id: FixID(kind, ordinal), place: .workbook,
            before: before.map { SensitiveText(value: $0, sensitivity: .content) },
            after: after.map { SensitiveText(value: $0, sensitivity: .content) }, loss: loss,
            recalculates: recalculates,
            mentions: kind == .longSheetName ? [told] : [], edits: edits)
    }

    static func node(_ part: String, _ path: [NodeStep], _ operation: ContentOperation) -> ContentEdit {
        ContentEdit(part: PartName(zipEntryName: part), site: .node(path), operation: operation)
    }

    static func cell(_ column: Int, _ field: CellField, _ operation: ContentOperation) throws -> ContentEdit {
        ContentEdit(
            part: PartName(zipEntryName: sheet), site: .cell(try #require(CellAddress(row: 1, column: column)), field),
            operation: operation)
    }

    /// The text of the only name becomes `#REF!`.
    static func name(_ text: String, _ kind: FixKind, book: String = "") async throws -> [ContentL2Failure.Reason] {
        let parts = parts(
            names: book + "<definedNames><definedName name=\"Value\">\(text)</definedName></definedNames>",
            more: [
                PackagePart(
                    table,
                    "<table xmlns=\"\(main)\" id=\"1\" displayName=\"Table1\" ref=\"A1:A3\"><tableColumns count=\"1\"><tableColumn id=\"1\" name=\"Qty\"/></tableColumns></table>"
                ),
                PackagePart(
                    "xl/worksheets/_rels/sheet1.xml.rels",
                    "<Relationships xmlns=\"\(package)/relationships\">" + link("rId1", "table", "../tables/table1.xml")
                        + "</Relationships>"),
            ])
        let path = [NodeStep("definedNames", book.isEmpty ? 1 : 2), NodeStep("definedName", 0)]
        return try await check(
            parts, [fix(kind, .alreadyLost, node(Case.book, path, .setText("#REF!")))],
            [(Case.book, "\"Value\">\(text)<", "\"Value\">#REF!<")])
    }
}

@Suite struct ContentRulesTests {
    // MARK: names

    @Test func deadNames() async throws {
        #expect(try await Case.name("", .emptyName) == [])
        #expect(try await Case.name("$#REF!.$A$1:$O$65", .nameLostSheet) == [])
        #expect(try await Case.name("[1]Data!$A$1", .nameLostLink) == [])
    }

    /// `#REF!` instead of a reference that still leads somewhere.
    @Test(arguments: [
        ("Data!$A$1", FixKind.emptyName), ("Data!$A$1", .nameLostSheet), ("$#REF!.$A$1+Data!$B$1", .nameLostSheet),
        ("$#REF!.$A$1+'second'!$B$1", .nameLostSheet), ("$#REF!.$A$1+Table1[Qty]", .nameLostSheet),
        ("$#REF!.$A$1+$B$1", .nameLostSheet), ("Data!$A$1", .nameLostLink), ("[1]Data!$A$1+Data!$A$1", .nameLostLink),
    ]) func liveNames(_ text: String, _ kind: FixKind) async throws {
        #expect(try await Case.name(text, kind) == [.heavierLoss])
    }

    @Test func liveLink() async throws {
        let book = "<externalReferences><externalReference r:id=\"rId9\"/></externalReferences>"
        #expect(try await Case.name("[1]Data!$A$1", .nameLostLink, book: book) == [.heavierLoss])
    }

    @Test func separators() async throws {
        func result(_ old: String, _ new: String) async throws -> [ContentL2Failure.Reason] {
            let path = [NodeStep("definedNames", 1), NodeStep("definedName", 0)]
            return try await Case.check(
                Case.parts(names: "<definedNames><definedName name=\"A\">\(old)</definedName></definedNames>"),
                [Case.fix(.nameSeparator, .none, Case.node(Case.book, path, .setText(new)))],
                [(Case.book, ">\(old)<", ">\(new)<")])
        }
        #expect(try await result("Data!$A$1;'a;b'!$B:$B", "Data!$A$1,'a;b'!$B:$B") == [])
        #expect(try await result("Data!$A$1;Data!$B$1", "Data!$A$1,Data!$B$2") == [.heavierLoss])
        #expect(try await result("SUM(1;2)", "SUM(1,2)") == [.heavierLoss])
        #expect(try await result("{1;2}", "{1,2}") == [.heavierLoss])
    }

    /// One name for every sheet, with the old address.
    @Test func localNames() async throws {
        func result(_ texts: [(id: String, text: String)], attributes: String = "") async throws
            -> [ContentL2Failure.Reason]
        {
            let old = "<definedName name=\"R\"\(attributes)>$A$1:$A$3</definedName>"
            let list = [NodeStep("definedNames", 1)]
            var edits = [Case.node(Case.book, list + [NodeStep("definedName", 0)], .remove)]
            for (id, text) in texts {
                let element = try #require(
                    SmallElement(
                        XMLName(.spreadsheetML, "definedName"),
                        [.init(XMLName(nil, "name"), "R"), .init(XMLName(nil, "localSheetId"), id)], text: text))
                edits.append(Case.node(Case.book, list, .insert(element, before: 0)))
            }
            let fix = ContentFix(id: FixID(.nameWithoutSheet, 1), place: .workbook, loss: .noticeable, edits: edits)
            let new = texts.map { "<definedName name=\"R\" localSheetId=\"\($0.id)\">\($0.text)</definedName>" }
            return try await Case.check(
                Case.parts(names: "<definedNames>\(old)</definedNames>"), [fix], [(Case.book, old, new.joined())])
        }
        #expect(try await result([("0", "Data!$A$1:$A$3"), ("1", "Second!$A$1:$A$3")]) == [])
        #expect(try await result([("0", "Data!$A$1:$A$3")]) == [.otherText])
        #expect(try await result([("0", "Data!$A$1:$A$3"), ("0", "Data!$A$1:$A$3")]) == [.otherText])
        #expect(try await result([("0", "Data!$A$1:$A$3"), ("1", "Data!$A$1:$A$3")]) == [.otherText])
        #expect(try await result([("0", "Data!$A$1:$A$3"), ("1", "Second!$A$1:$A$4")]) == [.otherText])
        // it was hidden, and is no more
        #expect(
            try await result([("0", "Data!$A$1:$A$3"), ("1", "Second!$A$1:$A$3")], attributes: " hidden=\"1\"")
                == [.otherText])
    }

    // MARK: relationships

    /// Many programs end every part with a new line.
    @Test func aNewLineAtTheEndChangesNothing() async throws {
        let (link, type) = (
            Case.link("rId9", "theme", "theme/theme1.xml"), Case.override("xl/theme/theme1.xml", "theme")
        )
        let parts = Case.parts(links: link, types: type).map { part in
            var part = part
            part.data.append(UInt8(ascii: "\n"))
            return part
        }
        let fix = Case.fix(
            .themeLost, .alreadyLost, Case.node(Case.links, [NodeStep("Relationship", 4)], .remove),
            Case.node(Case.types, [NodeStep("Override", 5)], .remove))
        #expect(try await Case.check(parts, [fix], [(Case.links, link, ""), (Case.types, type, "")]) == [])
    }

    @Test func deadLinks() async throws {
        func result(_ target: String, _ kind: String = "theme", part: String? = nil) async throws
            -> [ContentL2Failure.Reason]
        {
            let link = Case.link("rId9", kind, target)
            let parts = Case.parts(more: part.map { [PackagePart($0, "<a/>")] } ?? [], links: link)
            let edit = Case.node(Case.links, [NodeStep("Relationship", 4)], .remove)
            let fix = Case.fix(kind == "theme" ? .themeLost : .customPartLost, .alreadyLost, edit)
            return try await Case.check(parts, [fix], [(Case.links, link, "")])
        }
        #expect(try await result("theme/theme1.xml") == [])
        #expect(try await result("../customXml/item1.xml", "customXml") == [])
        #expect(try await result("theme/theme1.xml", part: "xl/theme/theme1.xml") == [.heavierLoss])
        #expect(try await result("/xl/theme/a%20b.xml", part: "xl/theme/a b.xml") == [.heavierLoss])
        #expect(try await result("theme/A.xml", part: "xl/theme/a.xml") == [.heavierLoss])
        #expect(try await result("chart/a.xml", "chartsheet") == [.heavierLoss])
    }

    /// What no relationship leads to is still in the file, whatever it is called.
    @Test(arguments: [
        PackagePart("xl/other.xml", "<?xml version=\"1.0\"?><!-- a --><x:sst xmlns:x=\"a\"/>"),
        PackagePart("xl/other.bin", "\u{FEFF}\n<sst/>"),
        PackagePart("XL/SharedStrings7.XML", "<a/>"),
        // whatever cannot be read may be the texts
        PackagePart("xl/broken.xml", "text"),
        PackagePart("xl/open.xml", "<sst"),
        PackagePart("xl/entity.bin", "<!DOCTYPE a><sst/>"),
    ])
    func strayTexts(stray: PackagePart) async throws {
        let fix = Case.fix(.missingString, .alreadyLost, try Case.cell(1, .content, .remove))
        let old = "<c r=\"A1\" t=\"s\"><v>5</v></c>"
        func result(_ more: [PackagePart]) async throws -> [ContentL2Failure.Reason] {
            try await Case.check(
                Case.parts(rows: "<row r=\"1\">\(old)</row>", more: more), [fix],
                [(Case.sheet, old, "<c r=\"A1\"/>")])
        }
        #expect(
            try await result([PackagePart("xl/media/image1.png", "picture"), PackagePart("xl/a.xml", "<a/>")]) == [])
        #expect(try await result([stray]) == [.heavierLoss])
    }

    /// Binary parts of ordinary workbooks, whose types have "xml" inside, are no place to look for what is lost.
    @Test func binaryNeighbours() async throws {
        let kind = "application/vnd.openxmlformats-officedocument."
        func type(_ part: String, _ type: String) -> String {
            "<Override PartName=\"/\(part)\" ContentType=\"\(type)\"/>"
        }
        var binaries = [
            PackagePart("xl/printerSettings/printerSettings1.bin", "P\0r\0i\0n\0t\0"),
            PackagePart("xl/embeddings/oleObject1.bin", ""),
            PackagePart("xl/embeddings/Microsoft_Excel_Sheet1.xlsx", ""),
        ]
        binaries[1].data = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]
        binaries[2].data = zip([PackagePart("a.xml", "<sst/>")])
        let types =
            type(binaries[0].name, kind + "spreadsheetml.printerSettings")
            + type(binaries[1].name, kind + "oleObject") + type(binaries[2].name, kind + "spreadsheetml.sheet")

        let cell = "<c r=\"A1\" t=\"s\"><v>5</v></c>"
        let string = try await Case.check(
            Case.parts(rows: "<row r=\"1\">\(cell)</row>", more: binaries, types: types),
            [Case.fix(.missingString, .alreadyLost, try Case.cell(1, .content, .remove))],
            [(Case.sheet, cell, "<c r=\"A1\"/>")])
        #expect(string == [])

        let link = Case.link("rId9", "theme", "theme/theme1.xml")
        let edit = Case.node(Case.links, [NodeStep("Relationship", 4)], .remove)
        let theme = try await Case.check(
            Case.parts(more: binaries, links: link, types: types), [Case.fix(.themeLost, .alreadyLost, edit)],
            [(Case.links, link, "")])
        #expect(theme == [])

        let names = "<definedNames><definedName name=\"Value\">[1]Data!$A$1</definedName></definedNames>"
        let name = Case.node(
            Case.book, [NodeStep("definedNames", 1), NodeStep("definedName", 0)], .setText("#REF!"))
        let book = try await Case.check(
            Case.parts(names: names, more: binaries, types: types),
            [Case.fix(.nameLostLink, .alreadyLost, name)], [(Case.book, "[1]Data!$A$1", "#REF!")])
        #expect(book == [])

        // markup by its type, with a parameter
        let broken = PackagePart("xl/a.bin", "text")
        let unread = try await Case.check(
            Case.parts(more: [broken], links: link, types: type(broken.name, "Application/XML; charset=utf-8")),
            [Case.fix(.themeLost, .alreadyLost, edit)], [(Case.links, link, "")])
        #expect(unread == [.heavierLoss])
    }

    /// The data of a person has the name and the root it likes. What another relationship leads to is not lost.
    @Test func strayCustomData() async throws {
        func result(_ path: String, type: String? = nil, more: String = "") async throws -> [ContentL2Failure.Reason] {
            let link = Case.link("rId9", "customXml", "../customXml/item1.xml")
            let types = type.map { "<Override PartName=\"/\(path)\" ContentType=\"\($0)\"/>" } ?? ""
            let edit = Case.node(Case.links, [NodeStep("Relationship", 4)], .remove)
            return try await Case.check(
                Case.parts(more: [PackagePart(path, "<mine/>")], links: link + more, types: types),
                [Case.fix(.customPartLost, .alreadyLost, edit)], [(Case.links, link, "")])
        }
        #expect(try await result("customXml/data.xml") == [.heavierLoss])
        #expect(try await result("other/data.bin", type: "application/vnd.acme+xml") == [.heavierLoss])
        #expect(
            try await result("customXml/data.xml", more: Case.link("rId10", "customXml", "../customXml/data.xml")) == []
        )
        #expect(
            try await result(
                "xl/a.xml", type: "application/vnd.openxmlformats-officedocument.spreadsheetml.comments+xml") == [])
    }

    @Test func strayParts() async throws {
        func theme(_ more: PackagePart...) async throws -> [ContentL2Failure.Reason] {
            let link = Case.link("rId9", "theme", "theme/theme9.xml")
            let edit = Case.node(Case.links, [NodeStep("Relationship", 4)], .remove)
            return try await Case.check(
                Case.parts(more: more, links: link), [Case.fix(.themeLost, .alreadyLost, edit)],
                [(Case.links, link, "")])
        }
        #expect(try await theme(PackagePart("xl/a.xml", "<a/>")) == [])
        #expect(try await theme(PackagePart("xl/a.xml", "<a:theme xmlns:a=\"a\"/>")) == [.heavierLoss])
        #expect(try await theme(PackagePart("xl/theme/theme1.xml", "<a/>")) == [.heavierLoss])

        // the format of the rule may be in styles that nothing leads to
        let rule = "<conditionalFormatting><cfRule dxfId=\"1\"/></conditionalFormatting>"
        let edit = Case.node(
            Case.sheet, [NodeStep("conditionalFormatting", 1), NodeStep("cfRule", 0)],
            .setAttribute(XMLName(nil, "dxfId"), nil))
        let formats = try await Case.check(
            Case.parts(after: rule, more: [PackagePart("xl/a.xml", "<styleSheet/>")]),
            [Case.fix(.missingRuleFormat, .alreadyLost, edit)], [(Case.sheet, " dxfId=\"1\"", "")])
        #expect(formats == [.heavierLoss])

        // a link to another workbook that the list of them does not have
        let names = "<definedNames><definedName name=\"Value\">[1]Data!$A$1</definedName></definedNames>"
        let name = Case.node(
            Case.book, [NodeStep("definedNames", 1), NodeStep("definedName", 0)], .setText("#REF!"))
        let link = try await Case.check(
            Case.parts(names: names, more: [PackagePart("xl/a.xml", "<externalLink/>")]),
            [Case.fix(.nameLostLink, .alreadyLost, name)], [(Case.book, "[1]Data!$A$1", "#REF!")])
        #expect(link == [.heavierLoss])
    }

    /// The words about the file, if their part is not there; nothing else of the package.
    @Test func lostProperties() async throws {
        func result(
            _ kind: String, _ target: String, _ more: PackagePart..., fix: FixKind = .propertiesLost
        ) async throws -> [ContentL2Failure.Reason] {
            let link = Case.link("rId2", kind, target)
            var parts = Case.parts(more: more)
            let index = try #require(parts.firstIndex { $0.name == "_rels/.rels" })
            let text = String(decoding: parts[index].data, as: UTF8.self)
            parts[index].data = Array(text.replacing("</Rel", with: link + "</Rel").utf8)
            let edit = Case.node("_rels/.rels", [NodeStep("Relationship", 1)], .remove)
            return try await Case.check(parts, [Case.fix(fix, .alreadyLost, edit)], [("_rels/.rels", link, "")])
        }
        #expect(try await result("extended-properties", "docProps/app.xml") == [])
        #expect(try await result("thumbnail", "docProps/thumbnail.wmf") == [])
        #expect(try await result("extended-properties", "docProps/app.xml", fix: .themeLost) == [.heavierLoss])
        #expect(try await result("officeDocument", "xl/other.xml") == [.heavierLoss])
        #expect(
            try await result("extended-properties", "docProps/app.xml", PackagePart("docProps/app.xml", "<a/>")) == [
                .heavierLoss
            ])
        #expect(
            try await result("extended-properties", "docProps/app.xml", PackagePart("app.xml", "<a/>")) == [
                .heavierLoss
            ])
    }

    @Test func lostSheets() async throws {
        let third = "xl/worksheets/sheet3.xml"
        func result(
            _ target: String, orphans: [String] = ["xl/worksheets/sheet3.xml"], old: String = "worksheets/none.xml"
        ) async throws -> [ContentL2Failure.Reason] {
            let link = Case.link("rId9", "worksheet", old)
            let parts = Case.parts(
                sheets:
                    "<sheet name=\"Data\" sheetId=\"1\" r:id=\"rId1\"/><sheet name=\"Lost\" sheetId=\"3\" r:id=\"rId9\"/><sheet name=\"Second\" sheetId=\"2\" r:id=\"rId2\"/>",
                more: orphans.map { PackagePart($0, "<worksheet xmlns=\"\(Case.main)\"/>") }, links: link,
                types: orphans.map { Case.override($0, "spreadsheetml.worksheet") }.joined())
            let edit = Case.node(
                Case.links, [NodeStep("Relationship", 4)], .setAttribute(XMLName(nil, "Target"), target))
            return try await Case.check(
                parts, [Case.fix(.lostSheetLink, .noticeable, edit)],
                [(Case.links, link, Case.link("rId9", "worksheet", target))])
        }
        #expect(try await result("worksheets/sheet3.xml") == [])
        #expect(try await result("worksheets/sheet2.xml") == [.otherText])
        #expect(try await result("worksheets/sheet3.xml", orphans: [third, "xl/worksheets/x.xml"]) == [.otherText])
        #expect(try await result("worksheets/a%20b.xml", orphans: ["xl/worksheets/a b.xml"]) == [.otherText])
        #expect(try await result("worksheets/sheet3.xml", old: "worksheets/sheet1.xml") == [.otherText])
    }

    /// A sheet is back when the copy finds it by an id of its own. `sheet`, `own`, `styles`: the ids in the source and in
    /// the copy, of the sheet, of its relationship and of the one of the styles.
    @Test func sheetsAreBackByAnIdOfTheirOwn() async throws {
        typealias IDs = (String, String)
        func result(
            sheet: IDs, own: IDs, styles: IDs = ("rId3", "rId3"), root: String = "worksheet", isNamed: Bool = true,
            book: String = Case.book
        ) async throws -> [ContentL2Failure.Reason] {
            var parts = Case.parts(
                sheets: "<sheet name=\"Data\" sheetId=\"1\" r:id=\"rId1\"/>"
                    + "<sheet name=\"Second\" sheetId=\"2\" r:id=\"\(sheet.0)\"/>")
            func change(_ part: String, _ old: String, _ new: String) throws {
                let index = try #require(parts.firstIndex { $0.name == part })
                parts[index].data = Array(
                    String(decoding: parts[index].data, as: UTF8.self).replacing(old, with: new).utf8)
            }
            func link(_ id: String) -> String { Case.link(id, "worksheet", "worksheets/sheet2.xml") }
            func style(_ id: String) -> String { Case.link(id, "styles", "styles.xml") }
            try change(Case.links, link("rId2"), link(own.0))
            try change(Case.links, style("rId3"), style(styles.0))
            try change(Case.second, "worksheet", root)
            parts = parts.map { part in
                guard part.name == Case.book else { return part }
                var part = PackagePart(book, "")
                part.data = parts.first { $0.name == Case.book }?.data ?? []
                return part
            }
            func renamed(_ index: Int, _ id: String) -> ContentEdit {
                Case.node(Case.links, [NodeStep("Relationship", index)], .setAttribute(XMLName(nil, "Id"), id))
            }
            var changes: [Case.Change] = []
            var edits: [ContentEdit] = []
            if sheet.0 != sheet.1 {
                edits.append(
                    Case.node(
                        Case.book, [NodeStep("sheets", 0), NodeStep("sheet", 1)],
                        .setAttribute(XMLName(.officeRelationships, "id"), sheet.1)))
                changes.append((Case.book, "\"2\" r:id=\"\(sheet.0)\"", "\"2\" r:id=\"\(sheet.1)\""))
            }
            if own.0 != own.1 {
                edits.append(renamed(1, own.1))
                changes.append((Case.links, link(own.0), link(own.1)))
            }
            var fixes = [
                ContentFix(id: FixID(.lostSheetLink, 1), place: .workbook, loss: .noticeable, edits: edits)
            ]
            if styles.0 != styles.1 {
                if isNamed { fixes.append(Case.fix(.emptyLinkID, .none, renamed(2, styles.1))) }
                changes.append((Case.links, style(styles.0), style(styles.1)))
            }
            return try await Case.check(parts, fixes, changes)
        }
        // the module gives the relationship the id the sheet asks for, or both a new one
        #expect(try await result(sheet: ("rId2", "rId2"), own: ("", "rId2")) == [])
        #expect(try await result(sheet: ("", "rId9"), own: ("", "rId9")) == [])
        #expect(try await result(sheet: ("rId2", "rId2"), own: ("", "rId2"), styles: ("", "rId9")) == [])
        // the styles have the same id and keep it, unless the sheet asks by it
        #expect(try await result(sheet: ("rId2", "rId2"), own: ("rId3", "rId2")) == [])
        #expect(try await !result(sheet: ("rId3", "rId2"), own: ("rId3", "rId2")).isEmpty)
        // `XL/WORKBOOK.XML` is the owner of `xl/_rels/workbook.xml.rels`
        #expect(try await result(sheet: ("rId2", "rId2"), own: ("rId3", "rId2"), book: "XL/WORKBOOK.XML") == [])
        // both are called nothing, as before
        #expect(try await result(sheet: ("rId2", ""), own: ("", "")).contains(.otherText))
        #expect(try await result(sheet: ("rId2", ""), own: ("", ""), styles: ("", "")).contains(.otherText))
        // the neighbour still has no id, or the same one, or one nobody was told of
        #expect(try await result(sheet: ("rId2", "rId2"), own: ("", "rId2"), styles: ("", "")) == [.undeclared])
        #expect(try await !result(sheet: ("rId2", "rId2"), own: ("", "rId2"), styles: ("", "rId2")).isEmpty)
        #expect(
            try await !result(sheet: ("rId2", "rId2"), own: ("", "rId2"), styles: ("", "rId9"), isNamed: false).isEmpty)
        #expect(try await !result(sheet: ("rId2", "rId2"), own: ("", "rId2"), styles: ("", "9 9")).isEmpty)
        #expect(try await !result(sheet: ("rId2", "rId2"), own: ("", "rId2"), styles: ("rId3", "rId9")).isEmpty)
        // it leads to something else
        #expect(try await result(sheet: ("rId2", "rId2"), own: ("", "rId2"), root: "chartsheet").contains(.otherText))
    }

    // MARK: whose cell it is

    /// A new formula or a value in its place, in a cell the list calls A1.
    private struct Swap {
        let kind: FixKind
        /// What stands inside `<c>`; "@" is where the attributes of the formula go.
        let old: String
        let new: String
        let type: String
        let loss: ContentLoss
        let edits: [(CellField, ContentOperation)]

        static let all = [
            Swap(
                kind: .badAddress, old: "<f@>SUM($f5a$5)</f><v>1</v>", new: "<v>1</v>", type: "", loss: .formula,
                edits: [(.formula, .remove)]),
            Swap(
                kind: .argumentCount, old: "<f@>FLOOR(B1,1,0)</f><v>1</v>",
                new: "<f@>_xlfn.FLOOR.MATH(B1,1,0)</f>", type: "", loss: .formula,
                edits: [(.formula, .setFormula("_xlfn.FLOOR.MATH(B1,1,0)")), (.value, .remove)]),
            Swap(
                kind: .notNumberFormula, old: "<f@>B1/B2</f><v>NaN</v>", new: "<f@>B1/B2</f>", type: "",
                loss: .none, edits: [(.value, .remove)]),
            Swap(
                kind: .missingStringFormula, old: "<f@>B1</f><v>7</v>", new: "<f@>B1</f>", type: " t=\"s\"",
                loss: .none, edits: [(.value, .remove)]),
        ]

        func cell(_ address: String, _ mark: String, isNew: Bool) -> String {
            // the type goes with the value
            "<c r=\"\(address)\"\(isNew ? "" : type)>\((isNew ? new : old).replacing("@", with: mark))</c>"
        }

        /// The module says `said`, and `rows` are those of the book before and after.
        func reasons(said: CellAddress, before: String, after: String) async throws -> [ContentL2Failure.Reason] {
            let fix = Case.fix(kind, loss, recalculates: kind != .badAddress)
            let edits = edits.map { field, operation in
                ContentEdit(
                    part: PartName(zipEntryName: Case.sheet), site: .cell(said, field), operation: operation)
            }
            func list(_ place: ContentPlace, _ before: SensitiveText?, _ after: SensitiveText?) -> [ContentFix] {
                [
                    ContentFix(
                        id: fix.id, place: place, before: before, after: after, loss: loss,
                        recalculates: fix.recalculates, edits: edits)
                ]
            }
            // the place and the texts of the same cell in a sheet that is in order
            let calculation = "<calcPr calcId=\"191029\"/>"
            let full = "<calcPr calcId=\"191029\" fullCalcOnLoad=\"1\"/>"
            func books(_ old: String, _ new: String) throws -> PairedBooks {
                try PairFiles.books(
                    Case.parts(rows: old, calculation: calculation),
                    Case.parts(rows: new, calculation: fix.recalculates ? full : calculation))
            }
            let name = said.description
            let row = "<row r=\"\(said.row)\">"
            let clean = try books(
                row + cell(name, "", isNew: false) + "</row>", row + cell(name, "", isNew: true) + "</row>")
            let line = try #require(try await withTrueLines(list(.workbook, nil, nil), in: clean).first)
            #expect(try await ContentL2.check([line], in: clean).passed, "\(kind)")
            return try await ContentL2.check([line], in: try books(before, after)).failures.map(\.reason)
        }
    }

    /// The formula of a group stands in a cell its own area does not begin with, and the list names the area.
    @Test func groupsWithAnOddArea() async throws {
        let (first, second) = try (
            #require(CellAddress(row: 1, column: 1)), #require(CellAddress(row: 2, column: 1))
        )
        for swap in Swap.all {
            for area in ["A1", "A1:A2", "B2", "A2:A1"] {
                for type in ["array", "shared", "dataTable"] {
                    let mark = " t=\"\(type)\" ref=\"\(area)\"\(type == "shared" ? " si=\"0\"" : "")"
                    let one = "<row r=\"1\"><c r=\"A1\"><v>5</v></c></row><row r=\"2\">"
                    let (old, new) = (
                        one + swap.cell("A2", mark, isNew: false) + "</row>",
                        one + swap.cell("A2", mark, isNew: true) + "</row>"
                    )
                    // the list names the first cell of the area, and another one changes
                    #expect(
                        try await !swap.reasons(said: first, before: old, after: new).isEmpty, "\(swap.kind) \(mark)")
                    // the right cell, but the formula or its value is not of this cell alone
                    if [.badAddress, .argumentCount].contains(swap.kind) {
                        #expect(
                            try await !swap.reasons(said: second, before: old, after: new).isEmpty,
                            "\(swap.kind) \(mark)")
                    }
                }
            }
        }
    }

    /// `SUM(UNIQUE(…)*2)` from Google: an ordinary formula would answer with the first item, so the copy has an array
    /// formula of this very cell.
    @Test func arrayFormulaOfOneCell() async throws {
        let address = try #require(CellAddress(row: 1, column: 1))
        func reasons(
            _ old: String, _ new: String, _ attributes: String, _ operation: (String) -> ContentOperation,
            _ consequences: Set<ContentConsequence> = [.letterCase, .blankIsZero, .fixedArea]
        ) async throws -> [ContentL2Failure.Reason] {
            func rows(_ formula: String) -> String { "<row r=\"1\"><c r=\"A1\"><f\(formula)</f><v>6</v></c></row>" }
            let books = try PairFiles.books(
                Case.parts(rows: rows(">" + old)), Case.parts(rows: rows(attributes + ">" + new)))
            let edit = ContentEdit(
                part: PartName(zipEntryName: Case.sheet), site: .cell(address, .formula), operation: operation(new))
            let fix = ContentFix(
                id: FixID(.functionPrefix, 1), place: .workbook, loss: .noticeable, consequences: consequences,
                edits: [edit])
            return try await ContentL2.check(try await withTrueLines([fix], in: books), in: books).failures.map(
                \.reason)
        }
        let (old, new) = ("SUM(UNIQUE(B1:B3)*2)", "SUM(_xlfn.UNIQUE(B1:B3)*2)")
        let own = " t=\"array\" ref=\"A1\""
        #expect(try await reasons(old, new, own, ContentOperation.setArrayFormula).isEmpty)
        for attributes in [
            "", " t=\"array\"", " t=\"array\" ref=\"A2\"", " t=\"array\" ref=\"A1:A2\"",
            " t=\"shared\" ref=\"A1\" si=\"0\"",
            own + " ca=\"1\"",
        ] {
            for operation in [ContentOperation.setArrayFormula, ContentOperation.setText, ContentOperation.setFormula] {
                #expect(try await !reasons(old, new, attributes, operation).isEmpty, "\(attributes)")
            }
        }
        // one number is the answer, so there is nothing that could grow
        let told: Set<ContentConsequence> = [.letterCase, .blankIsZero]
        #expect(try await reasons(old, new, own, ContentOperation.setArrayFormula, told).isEmpty)
        // here the answer is an array, and the list has to say that the cell shows its first item for good
        let (wide, first) = ("UNIQUE(ABS(UNIQUE(B1:B3)))", "_xlfn.UNIQUE(ABS(_xlfn.UNIQUE(B1:B3)))")
        #expect(try await reasons(wide, first, own, ContentOperation.setArrayFormula).isEmpty)
        #expect(try await !reasons(wide, first, own, ContentOperation.setArrayFormula, told).isEmpty)
        // nothing is lost in an ordinary formula
        let (whole, same) = ("SUM(UNIQUE(B1:B3))", "SUM(_xlfn.UNIQUE(B1:B3))")
        #expect(try await reasons(whole, same, "", ContentOperation.setText).isEmpty)
        #expect(try await !reasons(whole, same, own, ContentOperation.setArrayFormula).isEmpty)
        // which cell of the range Google took is not known
        let (range, both) = ("SUM(UNIQUE(B1:B3)*C1:C3)", "SUM(_xlfn.UNIQUE(B1:B3)*C1:C3)")
        #expect(try await !reasons(range, both, own, ContentOperation.setArrayFormula).isEmpty)
        #expect(try await !reasons(range, both, "", ContentOperation.setText).isEmpty)
        // a function that looks up takes the first item of the list in an array formula too
        for (old, new) in [
            ("SUM(XLOOKUP(UNIQUE(B1:B3),B1:B3,C1:C3))", "SUM(_xlfn.XLOOKUP(_xlfn.UNIQUE(B1:B3),B1:B3,C1:C3))"),
            ("SUM(XLOOKUP({1;2},B1:B3,C1:C3)+0)", "SUM(_xlfn.XLOOKUP({1;2},B1:B3,C1:C3)+0)"),
            ("SUM(VLOOKUP(UNIQUE(B1:B3),B1:C3,2,FALSE))", "SUM(VLOOKUP(_xlfn.UNIQUE(B1:B3),B1:C3,2,FALSE))"),
            (
                "SUM(INDEX(C1:C3,XMATCH(UNIQUE(B1:B3),B1:B3)))",
                "SUM(INDEX(C1:C3,_xlfn.XMATCH(_xlfn.UNIQUE(B1:B3),B1:B3)))"
            ),
            (
                "LET(x,XLOOKUP(UNIQUE(B1:B3),B1:B3,C1:C3),SUM(x))",
                "_xlfn.LET(_xlpm.x,_xlfn.XLOOKUP(_xlfn.UNIQUE(B1:B3),B1:B3,C1:C3),SUM(_xlpm.x))"
            ),
        ] {
            #expect(GoogleArrayCheck.arrayLoses(new))
            #expect(try await !reasons(old, new, own, ContentOperation.setArrayFormula).isEmpty, "\(new)")
            #expect(try await !reasons(old, new, "", ContentOperation.setText).isEmpty, "\(new)")
        }
        let (each, one) = (
            "SUM(INDEX(C1:C3,N(IF(1,MATCH(UNIQUE(B1:B3),B1:B3,0)))))",
            "SUM(INDEX(C1:C3,N(IF(1,MATCH(_xlfn.UNIQUE(B1:B3),B1:B3,0)))))"
        )
        #expect(try await reasons(each, one, own, ContentOperation.setArrayFormula).isEmpty)
        let (found, match) = ("SUM(XMATCH(UNIQUE(B1:B3),B1:B3))", "SUM(_xlfn.XMATCH(_xlfn.UNIQUE(B1:B3),B1:B3))")
        #expect(try await reasons(found, match, own, ContentOperation.setArrayFormula).isEmpty)
        let (two, columns) = (
            "SUM(IFNA(VLOOKUP(1,B1:D3,{2,3},FALSE),0))", "SUM(_xlfn.IFNA(VLOOKUP(1,B1:D3,{2,3},FALSE),0))"
        )
        #expect(try await reasons(two, columns, own, ContentOperation.setArrayFormula).isEmpty)
        #expect(try await !reasons(two, columns, "", ContentOperation.setText).isEmpty)
        // the answer of the cells themselves is not summed up
        #expect(!GoogleArrayCheck.arrayLoses("IFERROR(VLOOKUP(A2:A9,B1:C9,2,FALSE),0)"))
        #expect(!GoogleArrayCheck.arrayLoses("INDEX(C1:C3,MATCH(1,(A1:A3=1)*(B1:B3=2),0))"))
    }

    /// The address stands twice, or in a row of another number: nobody can say which cell the list means.
    @Test func cellsThatAreNotTheOnlyOnes() async throws {
        let address = try #require(CellAddress(row: 1, column: 1))
        for swap in Swap.all {
            let (old, new) = (swap.cell("A1", "", isNew: false), swap.cell("A1", "", isNew: true))
            let other = "<c r=\"A1\"><v>5</v></c>"
            func row(_ number: Int, _ cells: String...) -> String { "<row r=\"\(number)\">\(cells.joined())</row>" }
            for (before, after) in [
                (row(1, old, old), row(1, new, old)), (row(1, old, old), row(1, old, new)),
                (row(1, old, old), row(1, new, new)), (row(1, other, old), row(1, other, new)),
                (row(1, old, other), row(1, new, other)), (row(1, other) + row(1, old), row(1, other) + row(1, new)),
                (row(1, old) + row(1, other), row(1, new) + row(1, other)),
                (row(1, old) + row(1, old), row(1, new) + row(1, new)),
                (row(1, other) + row(2, old), row(1, other) + row(2, new)), (row(2, old), row(2, new)),
                (row(1, old) + row(2, other), row(1, new) + row(2, other)),
            ] {
                #expect(
                    try await !swap.reasons(said: address, before: before, after: after).isEmpty,
                    "\(swap.kind) \(before)")
            }
        }
    }

    // MARK: a new name of a sheet

    @Test func sheetNames() async throws {
        let long = "Sales by region and quarter, plan 2026"
        func result(
            _ name: String, _ old: String, _ new: String, shown: String? = nil
        ) async throws -> [ContentL2Failure.Reason] {
            let parts = Case.parts(
                rows: "<row r=\"1\"><c r=\"A1\"><f>\(old)</f><v>1</v></c></row>",
                sheets:
                    "<sheet name=\"\(long)\" sheetId=\"1\" r:id=\"rId1\"/><sheet name=\"Second\" sheetId=\"2\" r:id=\"rId2\"/>"
            )
            let edit = Case.node(
                Case.book, [NodeStep("sheets", 0), NodeStep("sheet", 0)], .setAttribute(XMLName(nil, "name"), name))
            return try await Case.check(
                parts,
                [
                    Case.fix(
                        .longSheetName, .noticeable, after: shown ?? name, edit,
                        try Case.cell(1, .formula, .setText(new)))
                ], [(Case.book, "name=\"\(long)\"", "name=\"\(name)\""), (Case.sheet, "<f>\(old)<", "<f>\(new)<")])
        }
        #expect(try await result("Sales", "'\(long)'!A1", "'Sales'!A1") == [])
        #expect(
            try await result("Sales", "SUM('\(long):Second'!A1,\"\(long)\")", "SUM('Sales:Second'!A1,\"\(long)\")")
                == [])
        #expect(try await result("It''s", "'\(long.uppercased())'!A1", "'It''''s'!A1") == [])
        #expect(try await result("Sales", "'\(long)'!A1", "Sales!A1") == [])
        for (name, new) in [
            ("Sales", "'Sales'!A2"), ("Sales", "'Second'!A1"), ("Sales", "'sales'!A1"), ("Sales", "'Sales'!A1+0"),
            ("A1", "A1!A1"),
        ] {
            #expect(try await result(name, "'\(long)'!A1", new) == [.otherText], "\(new)")
        }
        // a sheet of another workbook has kept its name
        #expect(try await result("Sales", "'[1]\(long)'!A1", "'[1]Sales'!A1") == [.otherText])
        for name in ["SECOND", "a/b", "'a", "", String(repeating: "x", count: 32)] {
            #expect(try await result(name, "'\(long)'!A1", "'\(name)'!A1").contains(.otherText), "\(name)")
        }
        #expect(try await result("Sales", "'\(long)'!A1", "'Sales'!A1", shown: "Other") == [.otherText])
    }

    /// The words of a person may look like an address, and stay.
    @Test func wordsLikeAnAddress() async throws {
        let long = "Sales by region and quarter, plan 2026"
        func result(_ attribute: String) async throws -> [ContentL2Failure.Reason] {
            let (old, new) = ("\(attribute)=\"'\(long)'!A1\"", "\(attribute)=\"'Sales'!A1\"")
            let parts = Case.parts(
                after: "<hyperlinks><hyperlink \(old)/></hyperlinks>",
                sheets:
                    "<sheet name=\"\(long)\" sheetId=\"1\" r:id=\"rId1\"/><sheet name=\"Second\" sheetId=\"2\" r:id=\"rId2\"/>"
            )
            let edits = [
                Case.node(
                    Case.book, [NodeStep("sheets", 0), NodeStep("sheet", 0)],
                    .setAttribute(XMLName(nil, "name"), "Sales")),
                Case.node(
                    Case.sheet, [NodeStep("hyperlinks", 1), NodeStep("hyperlink", 0)],
                    .setAttribute(XMLName(nil, attribute), "'Sales'!A1")),
            ]
            let fix = ContentFix(
                id: FixID(.longSheetName, 1), place: .workbook, loss: .noticeable,
                mentions: [ContentMention(kind: .formulaText, part: PartName(zipEntryName: Case.sheet), count: 1)],
                edits: edits)
            return try await Case.check(
                parts, [fix], [(Case.book, "name=\"\(long)\"", "name=\"Sales\""), (Case.sheet, old, new)])
        }
        #expect(try await result("location") == [])
        #expect(try await result("tooltip").contains(.otherText))
    }

    // MARK: cells

    /// One cell, A1, and what becomes of it.
    private func cell(
        _ old: String, _ new: String, _ fixes: [ContentFix], strings: String = "<si><t>one</t></si>",
        more: [Case.Change] = [], removed: Set<String> = [], calculation: String = "<calcPr calcId=\"191029\"/>",
        hasChain: Bool = false
    ) async throws -> [ContentL2Failure.Reason] {
        let parts = Case.parts(
            rows: "<row r=\"1\">\(old)</row>", strings: strings,
            more: hasChain ? [PackagePart(Case.chain, "<calcChain><c r=\"A1\"/></calcChain>")] : [],
            links: hasChain ? Case.link("rId9", "calcChain", "calcChain.xml") : "",
            types: hasChain ? Case.override(Case.chain, "spreadsheetml.calcChain") : "", calculation: calculation)
        return try await Case.check(
            parts, fixes, old == new ? more : [(Case.sheet, old, new)] + more, removed: removed)
    }

    private let asks: Case.Change = (Case.book, "calcId=\"191029\"", "calcId=\"191029\" fullCalcOnLoad=\"1\"")

    @Test func valuesOfFormulas() async throws {
        func result(
            _ value: String, type: String = "", _ kind: FixKind = .notNumberFormula, recalculates: Bool = true,
            more: [Case.Change],
            calculation: String = "<calcPr calcId=\"191029\"/>"
        ) async throws -> [ContentL2Failure.Reason] {
            var edits = [try Case.cell(1, .value, .remove)]
            if !type.isEmpty { edits.append(try Case.cell(1, .type, .remove)) }
            let fix = ContentFix(
                id: FixID(kind, 1), place: .workbook, loss: .none, recalculates: recalculates, edits: edits
            )
            return try await cell(
                "<c r=\"A1\"\(type)><f>1/0</f><v>\(value)</v></c>", "<c r=\"A1\"><f>1/0</f></c>", [fix], more: more,
                calculation: calculation)
        }
        #expect(try await result("NaN", more: [asks]) == [])
        #expect(try await result("7", type: " t=\"s\"", .missingStringFormula, more: [asks]) == [])
        // the reason is another one
        #expect(try await result("7", type: " t=\"s\"", more: [asks]) == [.otherText])
        #expect(try await result("NaN", .missingStringFormula, more: [asks]) == [.otherText])
        #expect(try await result("NaN", .totalsRow, more: [asks]) == [.otherText])
        // the values of an array are of all its cells
        let array = try await cell(
            "<c r=\"A1\" t=\"s\"><f t=\"array\" ref=\"A1:B1\">1/0</f><v>7</v></c>",
            "<c r=\"A1\"><f t=\"array\" ref=\"A1:B1\">1/0</f></c>",
            [
                Case.fix(
                    .missingStringFormula, .none, recalculates: true, try Case.cell(1, .value, .remove),
                    try Case.cell(1, .type, .remove))
            ], more: [asks])
        #expect(array == [.heavierLoss])
        #expect(try await result("#NAME?", type: " t=\"e\"", more: [asks]) == [.heavierLoss])
        // a good value
        #expect(try await result("5", more: [asks]) == [.heavierLoss])
        #expect(try await result("0", type: " t=\"s\"", more: [asks]) == [.heavierLoss])
        #expect(try await result("#REF!", type: " t=\"e\"", more: [asks]) == [.heavierLoss])
        // not asked to calculate, or nobody was told
        #expect(try await result("NaN", more: []) == [.recalculation])
        #expect(try await result("NaN", recalculates: false, more: [asks]) == [.recalculation])
        // it was asked before us
        #expect(try await result("NaN", more: [], calculation: "<calcPr fullCalcOnLoad=\"1\"/>") == [])
        // there was no place to ask in
        #expect(
            try await result(
                "NaN", more: [(Case.book, "</sheets>", "</sheets><calcPr fullCalcOnLoad=\"1\"/>")], calculation: "")
                == [])
        // the formula itself is gone
        let gone = try await cell(
            "<c r=\"A1\"><f>1</f><v>NaN</v></c>", "<c r=\"A1\"/>",
            [Case.fix(.notNumberFormula, .none, recalculates: true, try Case.cell(1, .value, .remove))], more: [asks])
        #expect(gone.contains(.otherText))
    }

    /// Excel is asked without need.
    @Test func calculationInVain() async throws {
        let fix = Case.fix(.missingString, .alreadyLost, try Case.cell(1, .content, .remove))
        let old = "<c r=\"A1\" s=\"1\" t=\"s\"><v>5</v></c>"
        #expect(try await cell(old, "<c r=\"A1\" s=\"1\"/>", [fix]) == [])
        #expect(try await cell(old, "<c r=\"A1\" s=\"1\"/>", [fix], more: [asks]) == [.recalculation])
        #expect(try await cell(old, "<c r=\"A1\"/>", [fix]) == [.undeclared])
        #expect(try await cell("<c r=\"A1\" t=\"s\"><v>0</v></c>", "<c r=\"A1\"/>", [fix]) == [.heavierLoss])
        #expect(try await cell("<c r=\"A1\"><v>0</v></c>", "<c r=\"A1\"/>", [fix]) == [.heavierLoss])
    }

    /// Where a formula is gone, `calcChain` goes too, with all that speaks of it; and never alone.
    @Test func calculationChain() async throws {
        let old = "<c r=\"A1\"><f>IF(1,2,$f5a$5)</f><v>10</v></c>"
        let new = "<c r=\"A1\"><v>10</v></c>"
        let fix = Case.fix(.badAddress, .formula, try Case.cell(1, .formula, .remove))
        let link: Case.Change = (Case.links, Case.link("rId9", "calcChain", "calcChain.xml"), "")
        let type: Case.Change = (Case.types, Case.override(Case.chain, "spreadsheetml.calcChain"), "")
        let all: Set = [Case.chain]
        #expect(try await cell(old, new, [fix]) == [])
        #expect(try await cell(old, new, [fix], more: [link, type], removed: all, hasChain: true) == [])
        #expect(try await cell(old, new, [fix], hasChain: true).allSatisfy { $0 == .calculationChain })
        #expect(try await !cell(old, new, [fix], hasChain: true).isEmpty)
        #expect(try await cell(old, new, [fix], more: [type], removed: all, hasChain: true) == [.calculationChain])
        #expect(try await cell(old, new, [fix], more: [link], removed: all, hasChain: true) == [.calculationChain])
        #expect(try await cell(old, new, [fix], more: [link, type], hasChain: true) == [.calculationChain])
        #expect(
            try await !cell(old, old, [], more: [link, type], removed: all, hasChain: true).isEmpty)

        // the value or its type is another one
        #expect(try await cell(old, "<c r=\"A1\" t=\"str\"><v>10</v></c>", [fix]) == [.otherText])
        #expect(try await cell(old, "<c r=\"A1\"><v>1</v></c>", [fix]) == [.otherText])
        // there was no number to keep, or nothing wrong with the address
        let error = "<c r=\"A1\" t=\"e\"><f>$f5a$5</f><v>#REF!</v></c>"
        #expect(try await cell(error, "<c r=\"A1\" t=\"e\"><v>#REF!</v></c>", [fix]) == [.otherText])
        #expect(
            try await cell("<c r=\"A1\"><f>$F$5</f><v>1</v></c>", "<c r=\"A1\"><v>1</v></c>", [fix]) == [.otherText])
        let shared = "<c r=\"A1\"><f t=\"shared\" si=\"0\" ref=\"A1:A2\">$f5a$5</f><v>1</v></c>"
        #expect(try await cell(shared, "<c r=\"A1\"><v>1</v></c>", [fix]) == [.otherText])
    }

    @Test func roundings() async throws {
        func result(_ old: String, _ new: String) async throws -> [ContentL2Failure.Reason] {
            let fix = Case.fix(.argumentCount, .formula, recalculates: true, try Case.cell(1, .formula, .setText(new)))
            return try await cell(
                "<c r=\"A1\"><f>\(old)</f><v>1</v></c>", "<c r=\"A1\"><f>\(new)</f></c>", [fix], more: [asks])
        }
        #expect(try await result("FLOOR(A2,1,0)+1", "_xlfn.FLOOR.MATH(A2,1,0)+1") == [])
        // the value goes with the formula; the reason why there was none needs a line of its own
        func value(_ old: String, _ more: ContentFix...) async throws -> [ContentL2Failure.Reason] {
            let new = "_xlfn.FLOOR.MATH(A2,1,0)"
            let fix = Case.fix(
                .argumentCount, .formula, recalculates: true, try Case.cell(1, .formula, .setText(new)),
                try Case.cell(1, .type, .remove))
            return try await cell(
                "<c r=\"A1\"\(old)</c>".replacing(">", with: "><f>FLOOR(A2,1,0)</f>", maxReplacements: 1),
                "<c r=\"A1\"><f>\(new)</f></c>", [fix] + more, more: [asks])
        }
        #expect(try await value(" t=\"e\"><v>#VALUE!</v>") == [])
        #expect(try await value(" t=\"e\">") == [])
        #expect(try await value(" t=\"s\"><v>7</v>") == [.otherText])
        let lost = Case.fix(
            .missingStringFormula, .none, recalculates: true, try Case.cell(1, .value, .remove),
            try Case.cell(1, .type, .remove))
        #expect(try await value(" t=\"s\"><v>7</v>", lost) == [])
        #expect(try await result("CEILING(MAX(A2,1))", "_xlfn.CEILING.MATH(MAX(A2,1))") == [])
        #expect(try await result("FLOOR(A2,1)", "_xlfn.FLOOR.MATH(A2,1)") == [.otherText])
        #expect(try await result("FLOOR(A2,1,0)", "_xlfn.FLOOR.MATH(A2,1,1)") == [.otherText])
        #expect(try await result("FLOOR(A2,1,0)", "_xlfn.CEILING.MATH(A2,1,0)") == [.otherText])
    }

    @Test func numbersAndErrors() async throws {
        func result(_ old: String, _ error: String) async throws -> [ContentL2Failure.Reason] {
            let fix = Case.fix(
                .notNumber, .data, try Case.cell(1, .value, .setText(error)), try Case.cell(1, .type, .setText("e")))
            return try await cell("<c r=\"A1\"><v>\(old)</v></c>", "<c r=\"A1\" t=\"e\"><v>\(error)</v></c>", [fix])
        }
        #expect(try await result("-Infinity", "#NUM!") == [])
        #expect(try await result("5", "#NUM!") == [.otherText])
        #expect(try await result("NaN", "#N/A") == [.otherText])
    }

    /// Of two cells only one was asked about.
    @Test func neighbours() async throws {
        let fix = Case.fix(.missingString, .alreadyLost, try Case.cell(1, .content, .remove))
        let old = "<c r=\"A1\" t=\"s\"><v>5</v></c><c r=\"B1\"><v>1</v></c>"
        #expect(try await cell(old, "<c r=\"A1\"/><c r=\"B1\"><v>1</v></c>", [fix]) == [])
        #expect(try await cell(old, "<c r=\"A1\"/><c r=\"B1\"><v>2</v></c>", [fix]) == [.undeclared])
        #expect(try await cell(old, "<c r=\"A1\"/>", [fix]) == [.undeclared])
        #expect(try await cell(old, "<c r=\"A1\"/><c r=\"B1\"><v>1</v></c><c r=\"C1\"/>", [fix]) == [.undeclared])
        #expect(try await cell(old, "<c r=\"B1\"><v>1</v></c><c r=\"A1\"/>", [fix]) == [.undeclared])
        #expect(try await cell(old, "<c r=\"A1\"/><!-- --><c r=\"B1\"><v>1</v></c>", [fix]) == [.undeclared])
    }

    // MARK: texts

    @Test func cutTexts() async throws {
        let limit = 32_767
        func result(
            _ old: String, _ new: String, space: String = "", shown: String? = nil
        ) async throws -> [ContentL2Failure.Reason] {
            let fix = Case.fix(
                .longText, .data, before: shown ?? old, after: new,
                Case.node(Case.strings, [NodeStep("si", 0), NodeStep("t", 0)], .setText(new)))
            return try await Case.check(
                Case.parts(strings: "<si><t>\(old)</t></si><si><t>one</t></si>"), [fix],
                [(Case.strings, "<t>\(old)", "<t\(space)>\(new)")])
        }
        let keeps = " xml:space=\"preserve\""
        let long = String(repeating: "x", count: limit - 1)
        #expect(try await result(long + "yz", long + "y") == [])
        #expect(try await result(long + "yz", long) == [.otherText])
        #expect(try await result(long + "yz", long + "z") == [.otherText])
        #expect(try await result(long + "y", long) == [.otherText])  // it was not too long
        #expect(try await result(long + "yz", long + "y", shown: long + "y") == [.otherText])
        #expect(try await result(long + "\u{1F600}", long) == [])
        #expect(try await result(long + "_x000a_z", long + "_x000a_") == [])
        #expect(try await result(long + "_x000a_z", long + "_") == [.otherText])
        // the blank at the end is new, one at the start is not
        #expect(try await result(long + " z", long + " ", space: keeps) == [])
        #expect(try await result(long + " z", long + " ") == [.undeclared])
        #expect(try await result(long + "yz", long + "y", space: keeps) == [.undeclared])
        let shifted = " " + long.dropLast()
        #expect(try await result(shifted + "yz", shifted + "y") == [])
        #expect(try await result(shifted + "yz", shifted + "y", space: keeps) == [])
    }

    /// The same long text in the list of strings and in another cell: each has a line.
    @Test func everyCutTextHasItsLine() async throws {
        let (old, new) = (String(repeating: "x", count: 32_768), String(repeating: "x", count: 32_767))
        func result(isTold: Bool) async throws -> [ContentL2Failure.Reason] {
            let string = Case.node(Case.strings, [NodeStep("si", 0), NodeStep("t", 0)], .setText(new))
            let cell = try Case.cell(
                2, .content, .setInlineString(new))
            let fixes =
                isTold
                ? [
                    Case.fix(.longText, .data, before: old, after: new, string),
                    Case.fix(.longText, .data, before: old, after: new, ordinal: 2, cell),
                ] : [Case.fix(.longText, .data, before: old, after: new, string, cell)]
            return try await Case.check(
                Case.parts(
                    rows:
                        "<row r=\"1\"><c r=\"A1\" t=\"s\"><v>0</v></c><c r=\"B1\" t=\"inlineStr\"><is><t>\(old)</t></is></c></row>",
                    strings: "<si><t>\(old)</t></si>"), fixes,
                [(Case.strings, old, new), (Case.sheet, old, new)])
        }
        #expect(try await result(isTold: true) == [])
        #expect(try await result(isTold: false) == [.otherText])
    }

    @Test func cutHeaders() async throws {
        func result(_ old: String, _ new: String) async throws -> [ContentL2Failure.Reason] {
            func written(_ text: String) -> String { text.replacing("&", with: "&amp;") }
            let path = [NodeStep("headerFooter", 1), NodeStep("oddHeader", 0)]
            return try await Case.check(
                Case.parts(after: "<headerFooter><oddHeader>\(written(old))</oddHeader></headerFooter>"),
                [Case.fix(.longHeader, .data, Case.node(Case.sheet, path, .setText(new)))],
                [(Case.sheet, ">\(written(old))<", ">\(written(new))<")])
        }
        let long = "&C" + String(repeating: "x", count: 252)
        #expect(try await result(long + "yz", long + "y") == [])
        #expect(try await result(long + "yz", long) == [.otherText])
        #expect(try await result(long + "&Pz", long) == [])
        #expect(try await result(long + "&Pz", long + "&") == [.otherText])
        #expect(try await result(long + "y", long) == [.otherText])
    }

    // MARK: elements

    /// One element after `sheetData`; the edit is in the element at `path` from it.
    private func element(
        _ old: String, _ new: String, _ kind: FixKind, _ loss: ContentLoss, _ path: [NodeStep],
        _ operations: ContentOperation...
    ) async throws -> [ContentL2Failure.Reason] {
        let fix = ContentFix(
            id: FixID(kind, 1), place: .workbook, loss: loss,
            edits: operations.map { Case.node(Case.sheet, path, $0) })
        return try await Case.check(Case.parts(after: old), [fix], [(Case.sheet, old, new)])
    }

    @Test func emptyElements() async throws {
        let list = [NodeStep("controls", 1)]
        #expect(try await element("<controls/>", "", .emptyList, .none, list, .remove) == [])
        #expect(
            try await element("<controls><control name=\"a\"/></controls>", "", .emptyList, .none, list, .remove)
                == [.heavierLoss])
        let rules = [NodeStep("conditionalFormatting", 1)]
        #expect(
            try await element(
                "<conditionalFormatting sqref=\"A1\"/>", "", .emptyRules, .none, rules, .remove) == [])
        #expect(
            try await element(
                "<conditionalFormatting sqref=\"A1\"><cfRule type=\"top10\"/></conditionalFormatting>", "", .emptyRules,
                .none, rules, .remove) == [.heavierLoss])
        // an element of the same bytes is not told from the one that was asked about
        #expect(
            try await element(
                "<controls/><controls/>", "<controls/>", .emptyList, .none, [NodeStep("controls", 2)], .remove)
                == [])
    }

    /// The size of a shape has the name of an extension, and the cells of a rule are not empty.
    @Test func whatOnlyLooksEmpty() async throws {
        let size = "<xfrm><ext cx=\"1\" cy=\"2\"/></xfrm>"
        #expect(
            try await element(
                size, "<xfrm></xfrm>", .emptyList, .none, [NodeStep("xfrm", 1), NodeStep("ext", 0)], .remove)
                == [.heavierLoss])
        let list = "<extLst><ext uri=\"{1}\"><controls/></ext></extLst>"
        #expect(try await element(list, "", .emptyList, .none, [NodeStep("extLst", 1)], .remove) == [])
        let cells = "<conditionalFormatting><sqref>A1</sqref></conditionalFormatting>"
        #expect(
            try await element(
                cells, "<conditionalFormatting></conditionalFormatting>", .emptyRules, .none,
                [NodeStep("conditionalFormatting", 1), NodeStep("sqref", 0)], .remove) == [.heavierLoss])
        #expect(
            try await element(cells, "", .emptyRules, .none, [NodeStep("conditionalFormatting", 1)], .remove) == [])
    }

    /// Every list of a filter on its own: "blank" in one says nothing about the other.
    @Test func blankFilters() async throws {
        func filters(_ blank: String, _ value: String) -> String {
            "<autoFilter><filterColumn><filters\(blank)>\(value)<filter val=\"a\"/></filters></filterColumn></autoFilter>"
        }
        let (blank, value) = (" blank=\"1\"", "<filter val=\"\"/>")
        let old = filters("", value) + filters("", value)
        func path(_ list: Int) -> [NodeStep] {
            [NodeStep("autoFilter", list), NodeStep("filterColumn", 0), NodeStep("filters", 0)]
        }
        func result(_ new: String, _ lists: [Int]) async throws -> [ContentL2Failure.Reason] {
            let edits =
                [1, 2].map { Case.node(Case.sheet, path($0) + [NodeStep("filter", 0)], .remove) }
                + lists.map { Case.node(Case.sheet, path($0), .setAttribute(XMLName(nil, "blank"), "1")) }
            let fix = ContentFix(id: FixID(.emptyFilterValue, 1), place: .workbook, loss: .none, edits: edits)
            return try await Case.check(Case.parts(after: old), [fix], [(Case.sheet, old, new)])
        }
        #expect(try await result(filters(blank, "") + filters(blank, ""), [1, 2]) == [])
        #expect(try await result(filters(blank, "") + filters("", ""), [1]) == [.heavierLoss])
    }

    @Test func anchors() async throws {
        let space = "http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing"
        func result(_ inside: String) async throws -> [ContentL2Failure.Reason] {
            let anchor = "<x:twoCellAnchor><x:from/><x:to/>\(inside)<x:clientData/></x:twoCellAnchor>"
            let parts = Case.parts(more: [PackagePart(Case.drawing, "<x:wsDr xmlns:x=\"\(space)\">\(anchor)</x:wsDr>")])
            return try await Case.check(
                parts,
                [
                    Case.fix(
                        .emptyAnchor, .alreadyLost, Case.node(Case.drawing, [NodeStep("twoCellAnchor", 0)], .remove))
                ],
                [(Case.drawing, anchor, "")])
        }
        #expect(try await result("") == [])
        #expect(try await result("<x:sp/>") == [.heavierLoss])
    }

    @Test func orders() async throws {
        let old = "<pageMargins/><mergeCells/>"
        #expect(
            try await element(old, "<mergeCells/><pageMargins/>", .elementOrder, .none, [], .reorder([0, 2, 1])) == [])
        // one is lost on the way
        #expect(
            try await !element(old, "<mergeCells/>", .elementOrder, .none, [], .reorder([0, 2, 1])).isEmpty)
        // neither the order it had nor the right one
        #expect(
            try await element(
                old, old.replacing("<pageMargins/><mergeCells/>", with: "<mergeCells/><pageMargins/>"), .elementOrder,
                .none, [], .reorder([2, 1, 0])) != [])
        #expect(
            try await element(
                "<mergeCells/><pageMargins/>", "<pageMargins/><mergeCells/>", .elementOrder, .none, [],
                .reorder([0, 2, 1])) == [.heavierLoss])
        // equal names have an order that means something
        let rules = "<conditionalFormatting sqref=\"A1\"/><conditionalFormatting sqref=\"B1\"/>"
        #expect(
            try await element(
                rules, "<conditionalFormatting sqref=\"B1\"/><conditionalFormatting sqref=\"A1\"/>", .elementOrder,
                .none,
                [], .reorder([0, 2, 1])) == [.heavierLoss])
    }

    @Test func merges() async throws {
        let twice = "<mergeCells count=\"2\"><mergeCell ref=\"A1:B1\"/><mergeCell ref=\"A1:B1\"/></mergeCells>"
        let path = [NodeStep("mergeCells", 1), NodeStep("mergeCell", 1)]
        for (count, reasons) in [("1", []), ("2", [ContentL2Failure.Reason.otherText])] {
            let once = "<mergeCells count=\"\(count)\"><mergeCell ref=\"A1:B1\"/></mergeCells>"
            #expect(try await element(twice, once, .mergeOverlap, .none, path, .remove) == reasons)
        }
        #expect(
            try await element(
                twice, "<mergeCells count=\"3\"><mergeCell ref=\"A1:B1\"/></mergeCells>", .mergeOverlap, .none, path,
                .remove
            ).isEmpty == false)
        let other = "<mergeCells count=\"2\"><mergeCell ref=\"A1:B1\"/><mergeCell ref=\"A2:B2\"/></mergeCells>"
        #expect(
            try await element(
                other, "<mergeCells count=\"1\"><mergeCell ref=\"A1:B1\"/></mergeCells>", .mergeOverlap, .none, path,
                .remove) == [.heavierLoss])
        // both of a pair
        let edits = [0, 1].map {
            Case.node(Case.sheet, [NodeStep("mergeCells", 1), NodeStep("mergeCell", $0)], .remove)
        }
        let fix = ContentFix(id: FixID(.mergeOverlap, 1), place: .workbook, loss: .none, edits: edits)
        #expect(
            try await Case.check(Case.parts(after: twice), [fix], [(Case.sheet, twice, "<mergeCells count=\"0\"/>")])
                == [.heavierLoss])
    }

    @Test func attributes() async throws {
        let pane =
            "<sheetViews><sheetView><pane xSplit=\"1\" ySplit=\"2\" topLeftCell=\"A1\" state=\"frozen\"/></sheetView></sheetViews>"
        let path = [NodeStep("sheetViews", 1), NodeStep("sheetView", 0), NodeStep("pane", 0)]
        let corner = XMLName(nil, "topLeftCell")
        #expect(
            try await element(
                pane, pane.replacing("A1", with: "B3"), .frozenPane, .none, path, .setAttribute(corner, "B3")) == [])
        #expect(
            try await element(
                pane, pane.replacing("A1", with: "B2"), .frozenPane, .none, path, .setAttribute(corner, "B2"))
                == [.heavierLoss])
        #expect(
            try await element(
                pane, pane.replacing("xSplit=\"1\"", with: "xSplit=\"0\""), .frozenPane, .none, path,
                .setAttribute(XMLName(nil, "xSplit"), "0")) == [.heavierLoss])

        // the format of a rule is there
        let rule = "<conditionalFormatting><cfRule dxfId=\"1\"/></conditionalFormatting>"
        for (formats, reasons) in [("<dxf/>", []), ("<dxf/><dxf/>", [ContentL2Failure.Reason.heavierLoss])] {
            let edit = Case.node(
                Case.sheet, [NodeStep("conditionalFormatting", 1), NodeStep("cfRule", 0)],
                .setAttribute(XMLName(nil, "dxfId"), nil))
            let result = try await Case.check(
                Case.parts(after: rule, styles: "<dxfs>\(formats)</dxfs>"),
                [Case.fix(.missingRuleFormat, .alreadyLost, edit)], [(Case.sheet, " dxfId=\"1\"", "")])
            #expect(result == reasons)
        }
    }

    @Test func pivotTypes() async throws {
        let part = "xl/pivotCache/pivotCacheDefinition1.xml"
        let space = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
        func result(
            _ old: String, _ values: String, _ new: [String: String?], _ written: String
        ) async throws -> [ContentL2Failure.Reason] {
            func field(_ attributes: String) -> String { "<sharedItems \(attributes)>\(values)</sharedItems>" }
            let parts = Case.parts(more: [
                PackagePart(
                    part,
                    "<pivotCacheDefinition xmlns=\"\(space)\"><cacheFields><cacheField name=\"a\">\(field(old))</cacheField></cacheFields></pivotCacheDefinition>"
                )
            ])
            let path = [NodeStep("cacheFields", 0), NodeStep("cacheField", 0), NodeStep("sharedItems", 0)]
            let fix = ContentFix(
                id: FixID(.pivotTypes, 1), place: .workbook, loss: .none,
                edits: new.map { Case.node(part, path, .setAttribute(XMLName(nil, $0.key), $0.value)) })
            return try await Case.check(parts, [fix], [(part, old, written)])
        }
        let numbers: [String: String?] = [
            "containsNumber": nil, "containsInteger": nil, "minValue": nil, "maxValue": nil,
        ]
        let words = " containsNumber=\"1\" containsInteger=\"1\" minValue=\"1\" maxValue=\"2\""
        let dates = "containsDate=\"1\" containsMixedTypes=\"1\""
        let list = "<d v=\"2026-01-01T00:00:00\"/><n v=\"1\"/>"
        #expect(try await result(dates + words, "", numbers, dates) == [])
        // the bounds alone, or one of them
        let bounds: [String: String?] = ["minValue": nil, "maxValue": nil]
        #expect(try await result(dates + " minValue=\"1\" maxValue=\"2\"", "", bounds, dates) == [])
        #expect(try await result(dates + " maxValue=\"2\"", "", ["maxValue": nil], dates) == [])
        // no bounds, no dates
        #expect(
            try await result(dates + " containsNumber=\"1\"", "", ["containsNumber": nil], dates) == [.heavierLoss])
        let mixed = "containsMixedTypes=\"1\""
        #expect(try await result(mixed + words, "", numbers, mixed) == [.heavierLoss])
        // with a list Excel does not open the copy either
        for values in [list, "<d v=\"2026-01-01T00:00:00\"/><m/>", "<d v=\"2026-01-01T00:00:00\"/>", "<n v=\"1\"/>"] {
            #expect(try await result(dates + words, values, numbers, dates) == [.heavierLoss])
        }
        // one word left, one more changed
        var some = numbers
        some["maxValue"] = .none
        #expect(try await result(dates + words, "", some, dates + " maxValue=\"2\"") == [.heavierLoss])
        var more = numbers
        more["containsBlank"] = "1"
        #expect(try await result(dates + words, "", more, dates + " containsBlank=\"1\"") == [.heavierLoss])
        // numbers alone keep their words
        #expect(
            try await result(
                "containsSemiMixedTypes=\"0\"" + words, "<n v=\"1\"/>", numbers, "containsSemiMixedTypes=\"0\"") == [
                    .heavierLoss
                ])
    }

    @Test func validations() async throws {
        func result(
            _ old: String, _ new: String, _ kind: FixKind, _ loss: ContentLoss
        ) async throws -> [ContentL2Failure.Reason] {
            func list(_ text: String) -> String {
                "<dataValidations><dataValidation><formula1>\(text)</formula1></dataValidation></dataValidations>"
            }
            let path = [NodeStep("dataValidations", 1), NodeStep("dataValidation", 0), NodeStep("formula1", 0)]
            return try await element(list(old), list(new), kind, loss, path, .setText(new))
        }
        #expect(try await result("#REF!!$A$1:$A$3", "#REF!", .validationLostSheet, .alreadyLost) == [])
        #expect(try await result("Data!$A$1:$A$3", "#REF!", .validationLostSheet, .alreadyLost) == [.heavierLoss])
        #expect(try await result("#REF!!$A$1+Data!$A$1", "#REF!", .validationLostSheet, .alreadyLost) == [.heavierLoss])
        // there is no such table
        #expect(
            try await result("Lost[Qty]", "INDIRECT(\"Lost[Qty]\")", .validationTable, .noticeable) == [.heavierLoss])
    }

    @Test func styles() async throws {
        func result(
            _ old: String, _ new: String, _ kind: FixKind, _ path: [NodeStep], _ name: String, _ value: String,
            styles: String, before: String? = nil
        ) async throws -> [ContentL2Failure.Reason] {
            try await Case.check(
                Case.parts(styles: styles),
                [
                    Case.fix(
                        kind, .noticeable, before: before,
                        Case.node(Case.styles, path, .setAttribute(XMLName(nil, name), value)))
                ],
                [(Case.styles, old, new)])
        }
        let fonts = "<fonts><font><sz val=\"11\"/></font><font><sz val=\"0\"/></font></fonts>"
        let size = [NodeStep("fonts", 0), NodeStep("font", 1), NodeStep("sz", 0)]
        #expect(try await result("val=\"0\"", "val=\"11\"", .fontSize, size, "val", "11", styles: fonts) == [])
        #expect(
            try await result("val=\"0\"", "val=\"12\"", .fontSize, size, "val", "12", styles: fonts) == [.otherText])
        #expect(
            try await result(
                "<sz/>", "<sz val=\"11\"/>", .fontSize, size, "val", "11",
                styles: fonts.replacing(" val=\"0\"", with: ""), before: "") == [])
        let xf = fonts + "<cellXfs><xf fontId=\"1\"/><xf fontId=\"2\"/></cellXfs>"
        func format(_ index: Int) -> [NodeStep] { [NodeStep("cellXfs", 1), NodeStep("xf", index)] }
        #expect(try await result("fontId=\"2\"", "fontId=\"0\"", .cellFont, format(1), "fontId", "0", styles: xf) == [])
        let codes = "<numFmts><numFmt numFmtId=\"165\" formatCode=\"0&quot;&quot; k&quot;\"/></numFmts>"
        #expect(
            try await result(
                "0&quot;&quot; k&quot;", "0&quot; k&quot;", .numberFormat,
                [NodeStep("numFmts", 0), NodeStep("numFmt", 0)],
                "formatCode", "0\" k\"", styles: codes) == [])
        #expect(
            try await result(
                "0&quot;&quot; k&quot;", "0", .numberFormat, [NodeStep("numFmts", 0), NodeStep("numFmt", 0)],
                "formatCode", "0", styles: codes) == [.otherText])
    }

    // MARK: the package

    /// Relationships another reader may understand otherwise: the place is not where the list has it, and the file is
    /// to blame.
    @Test func damagedRelationships() async throws {
        let cell = "<c r=\"A1\" t=\"s\"><v>5</v></c>"
        var parts = Case.parts(rows: "<row r=\"1\">\(cell)</row>")
        func books() throws -> PairedBooks {
            try PairFiles.books(
                parts,
                parts.map { part in
                    var part = part
                    if part.name == Case.sheet {
                        part.data = Array(
                            String(decoding: part.data, as: UTF8.self).replacing(cell, with: "<c r=\"A1\"/>").utf8)
                    }
                    return part
                })
        }
        let fix = Case.fix(.missingString, .alreadyLost, try Case.cell(1, .content, .remove))
        let list = try await withTrueLines([fix], in: books())
        #expect(try await ContentL2.check(list, in: books()).passed)
        let links = try #require(parts.firstIndex { $0.name == Case.links })
        parts[links].data = Array(
            String(decoding: parts[links].data, as: UTF8.self).replacing(
                "openxmlformats.org/officeDocument/2006/relationships/worksheet",
                with: "openxMlformats.org/officeDocument/2006/relationships/worksheet"
            ).utf8)
        // for this module the part is no sheet
        let other = list.map {
            ContentFix(
                id: $0.id, place: .part(PartName(zipEntryName: Case.sheet)), before: $0.before, after: $0.after,
                loss: $0.loss, edits: $0.edits)
        }
        let failures = try await ContentL2.check(other, in: books()).failures
        #expect(failures.map(\.reason) == [.unreadable] && failures.first?.part == PartName(zipEntryName: Case.links))
    }

    @Test func extraParts() async throws {
        let parts = Case.parts(more: [PackagePart("docProps/app.xml", "<a/>")])
        #expect(try await Case.check(parts, [], []) == [])
        #expect(try await Case.check(parts, [], [], removed: ["docProps/app.xml"]) == [.undeclared])
        #expect(try await Case.check(parts, [], [("docProps/app.xml", "<a/>", "<a></a>")]) == [.undeclared])
        #expect(try await Case.check(parts, [], [("docProps/app.xml", "<a/>", "<a>")]) == [.unreadable])
        let more = try PairFiles.books(parts, parts + [PackagePart("a.xml", "<a/>")])
        #expect(try await ContentL2.check([], in: more).failures.map(\.reason) == [.undeclared])
        let empty = ContentFix(id: FixID(.emptyName, 1), place: .workbook, loss: .none, edits: [])
        #expect(try await Case.check(parts, [empty], []) == [.notApplied])
    }
}
