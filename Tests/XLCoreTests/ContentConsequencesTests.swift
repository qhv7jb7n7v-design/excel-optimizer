import Testing

@testable import XLCore
@testable import XLPackage

/// A sheet got a shorter name, and one place still says the old one. Neither the list nor the copy says so by a
/// difference: only a search of the whole copy can.
@Suite struct ContentConsequencesTests {
    private static let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
    private static let office = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
    private static let package = "http://schemas.openxmlformats.org/package/2006"
    private static let old = "Sales by region and quarter, it's 2026"
    private static let quoted = "'Sales by region and quarter, it''s 2026'"

    private func parts(_ sheet: String, _ more: [PackagePart], types: String = "", links: String = "") -> [PackagePart]
    {
        [
            PackagePart(
                "[Content_Types].xml",
                "<Types xmlns=\"\(Self.package)/content-types\"><Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/><Default Extension=\"xml\" ContentType=\"application/xml\"/><Override PartName=\"/xl/workbook.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml\"/><Override PartName=\"/xl/worksheets/sheet1.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml\"/>\(types)</Types>"
            ),
            PackagePart(
                "_rels/.rels",
                "<Relationships xmlns=\"\(Self.package)/relationships\"><Relationship Id=\"rId1\" Type=\"\(Self.office)/officeDocument\" Target=\"xl/workbook.xml\"/></Relationships>"
            ),
            PackagePart(
                "xl/workbook.xml",
                "<workbook xmlns=\"\(Self.main)\" xmlns:r=\"\(Self.office)\"><sheets><sheet name=\"\(Self.old)\" sheetId=\"1\" r:id=\"rId1\"/></sheets><definedNames><definedName name=\"R\">$A$1</definedName></definedNames></workbook>"
            ),
            PackagePart(
                "xl/_rels/workbook.xml.rels",
                "<Relationships xmlns=\"\(Self.package)/relationships\"><Relationship Id=\"rId1\" Type=\"\(Self.office)/worksheet\" Target=\"worksheets/sheet1.xml\"/>\(links)</Relationships>"
            ),
            PackagePart(
                "xl/worksheets/sheet1.xml",
                "<worksheet xmlns=\"\(Self.main)\" xmlns:r=\"\(Self.office)\">\(sheet)</worksheet>"),
        ] + more
    }

    private func step(_ name: String, _ index: Int) -> NodeStep { NodeStep(name, index) }

    /// The sheet is called "Sales" now, and nothing else has changed.
    private func rename(
        _ sheet: String = "<sheetData/>", _ more: [PackagePart] = [], mentions: [(ContentMention.Kind, String)] = [],
        types: String = "", links: String = ""
    ) async throws -> [ContentL2Failure] {
        let parts = parts(sheet, more, types: types, links: links)
        var copy = parts
        copy[2].data = Array(
            String(decoding: parts[2].data, as: UTF8.self).replacing(Self.old, with: "Sales").utf8)
        let edit = ContentEdit(
            part: PartName(zipEntryName: "xl/workbook.xml"), site: .node([step("sheets", 0), step("sheet", 0)]),
            operation: .setAttribute(XMLName(nil, "name"), "Sales"))
        let fix = ContentFix(
            id: FixID(.longSheetName, 1), place: .workbook, loss: .noticeable,
            mentions: mentions.map { ContentMention(kind: $0.0, part: PartName(zipEntryName: $0.1), count: 1) },
            edits: [edit])
        let books = try PairFiles.books(parts, copy)
        return try await ContentL2.check(try await withTrueLines([fix], in: books), in: books).failures
    }

    private func cell(_ formula: String) -> String {
        "<sheetData><row r=\"1\"><c r=\"A1\"><f>\(formula)</f><v>1</v></c></row></sheetData>"
    }

    private func isForgotten(_ failures: [ContentL2Failure]) -> Bool {
        failures.map(\.reason) == [.forgottenMention] && failures.first?.culprit?.kind == .longSheetName
    }

    @Test func forgottenInSheet() async throws {
        #expect(try await rename() == [])
        for sheet in [
            cell("\(Self.quoted)!A1"), cell("SUM(\(Self.quoted.uppercased())!A1)"), cell("[0]\(Self.quoted)!A1"),
            cell("SUM('Sales:\(Self.quoted.dropFirst())!A1)"),
            "<sheetData/><hyperlinks><hyperlink ref=\"A1\" location=\"\(Self.quoted)!A1\"/></hyperlinks>",
            "<sheetData/><dataConsolidate><dataRefs><dataRef ref=\"A1\" sheet=\"\(Self.old)\"/></dataRefs></dataConsolidate>",
            "<sheetData/><dataValidations><dataValidation><formula1>\(Self.quoted)!A1</formula1></dataValidation></dataValidations>",
            // an element nobody knows
            "<sheetData/><extLst><ext><a:b xmlns:a=\"urn:a\" c=\"\(Self.old)\"/></ext></extLst>",
            "<sheetData/><extLst><ext><a:b xmlns:a=\"urn:a\">\(Self.old)</a:b></ext></extLst>",
        ] {
            #expect(isForgotten(try await rename(sheet)), "\(sheet)")
            // a word about formulas does not cover a reference
            let mention = (ContentMention.Kind.formulaText, "xl/worksheets/sheet1.xml")
            #expect(isForgotten(try await rename(sheet, mentions: [mention])), "\(sheet)")
        }
    }

    /// Words, and sheets of other workbooks.
    @Test func notForgotten() async throws {
        for sheet in [
            cell("'[1]\(Self.quoted.dropFirst())!A1"), cell("Table1[\(Self.old)]"),
            "<sheetData><row r=\"1\"><c r=\"A1\" t=\"str\"><v>\(Self.old)</v></c><c r=\"B1\" t=\"inlineStr\"><is><t>\(Self.old)</t></is></c></row></sheetData>",
            "<sheetData/><headerFooter><oddHeader>\(Self.old)</oddHeader></headerFooter>",
            "<sheetData/><hyperlinks><hyperlink ref=\"A1\" location=\"Sales!A1\" display=\"\(Self.old)\"/></hyperlinks>",
        ] {
            #expect(try await rename(sheet) == [], "\(sheet)")
        }
    }

    @Test func toldOf() async throws {
        let sheet = "xl/worksheets/sheet1.xml"
        let formula = cell("INDIRECT(\"\(Self.quoted)!A1\")")
        #expect(isForgotten(try await rename(formula)))
        #expect(isForgotten(try await rename(formula, mentions: [(.macro, sheet)])))
        #expect(isForgotten(try await rename(formula, mentions: [(.formulaText, "xl/worksheets/sheet2.xml")])))
        #expect(try await rename(formula, mentions: [(.formulaText, sheet)]) == [])

        let app = PackagePart(
            "docProps/app.xml",
            "<Properties xmlns=\"\(Self.office.replacing("relationships", with: "extended-properties"))\" xmlns:vt=\"\(Self.office.replacing("relationships", with: "docPropsVTypes"))\"><TitlesOfParts><vt:vector><vt:lpstr>\(Self.old)</vt:lpstr></vt:vector></TitlesOfParts></Properties>"
        )
        #expect(isForgotten(try await rename("<sheetData/>", [app])))
        #expect(try await rename("<sheetData/>", [app], mentions: [(.documentProperties, app.name)]) == [])

        let connections = PackagePart(
            "xl/connections.xml",
            "<connections xmlns=\"\(Self.main)\"><connection name=\"a\"><dbPr command=\"SELECT * FROM [\(Self.old)$]\"/></connection></connections>"
        )
        #expect(isForgotten(try await rename("<sheetData/>", [connections])))
        #expect(try await rename("<sheetData/>", [connections], mentions: [(.connection, connections.name)]) == [])
    }

    @Test func forgottenElsewhere() async throws {
        let chart = "http://schemas.openxmlformats.org/drawingml/2006/chart"
        for more in [
            PackagePart("xl/charts/chart1.xml", "<c:x xmlns:c=\"\(chart)\"><c:f>\(Self.quoted)!$A$1</c:f></c:x>"),
            PackagePart(
                "xl/charts/chart1.xml",
                "<c:x xmlns:c=\"\(chart)\"><c:pivotSource><c:name>[Book.xlsx]\(Self.old)!P</c:name></c:pivotSource></c:x>"
            ),
            PackagePart(
                "xl/pivotCache/pivotCacheDefinition1.xml",
                "<pivotCacheDefinition xmlns=\"\(Self.main)\"><cacheSource><worksheetSource ref=\"A1\" sheet=\"\(Self.old)\"/></cacheSource></pivotCacheDefinition>"
            ),
            PackagePart(
                "xl/drawings/_rels/drawing1.xml.rels",
                "<Relationships xmlns=\"\(Self.package)/relationships\"><Relationship Id=\"rId1\" Type=\"\(Self.office)/hyperlink\" Target=\"#\(Self.quoted.replacing(" ", with: "%20"))!A1\"/></Relationships>"
            ),
            PackagePart("xl/activeX/activeX1.bin", "\u{1}\u{2}\(Self.quoted)!A1:A3\u{0}"),
            PackagePart("xl/strange.xml", "<a b=\"\(Self.old)\"/>"),
        ] {
            #expect(isForgotten(try await rename("<sheetData/>", [more])), "\(more.name)")
        }
        // the title of a chart, a string of a cell, a value of another workbook
        for more in [
            PackagePart(
                "xl/charts/chart1.xml",
                "<c:x xmlns:c=\"\(chart)\"><c:v>\(Self.old)</c:v><a:t xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\">\(Self.old)</a:t></c:x>"
            ), PackagePart("xl/sharedStrings.xml", "<sst xmlns=\"\(Self.main)\"><si><t>\(Self.old)</t></si></sst>"),
            PackagePart(
                "xl/externalLinks/externalLink1.xml",
                "<externalLink xmlns=\"\(Self.main)\"><externalBook><sheetNames><sheetName val=\"\(Self.old)\"/></sheetNames></externalBook></externalLink>"
            ),
        ] {
            #expect(try await rename("<sheetData/>", [more]) == [], "\(more.name)")
        }
    }

    // MARK: names for every sheet

    /// The name "R" is one of the sheet now.
    @Test func localNames() async throws {
        func result(_ sheet: String, _ more: [PackagePart] = []) async throws -> [ContentL2Failure.Reason] {
            let parts = parts(sheet, more)
            let list = [step("definedNames", 1)]
            var copy = parts
            let new = "<definedName name=\"R\" localSheetId=\"0\">\(Self.quoted)!$A$1</definedName>"
            copy[2].data = Array(
                String(decoding: parts[2].data, as: UTF8.self).replacing(
                    "<definedName name=\"R\">$A$1</definedName>", with: new
                ).utf8)
            let element = try #require(
                SmallElement(
                    XMLName(.spreadsheetML, "definedName"),
                    [.init(XMLName(nil, "name"), "R"), .init(XMLName(nil, "localSheetId"), "0")],
                    text: "\(Self.quoted)!$A$1"))
            let workbook = PartName(zipEntryName: "xl/workbook.xml")
            let fix = ContentFix(
                id: FixID(.nameWithoutSheet, 1), place: .workbook, loss: .noticeable,
                edits: [
                    ContentEdit(part: workbook, site: .node(list + [step("definedName", 0)]), operation: .remove),
                    ContentEdit(part: workbook, site: .node(list), operation: .insert(element, before: 0)),
                ])
            let books = try PairFiles.books(parts, copy)
            return try await ContentL2.check(try await withTrueLines([fix], in: books), in: books).failures.map(
                \.reason)
        }
        #expect(try await result(cell("SUM(R)")) == [])
        let chart = PackagePart(
            "xl/charts/chart1.xml",
            "<c:x xmlns:c=\"http://schemas.openxmlformats.org/drawingml/2006/chart\"><c:f>R</c:f></c:x>")
        #expect(try await result("<sheetData/>", [chart]) == [.forgottenMention])
    }

    // MARK: orphans

    @Test func orphanGroups() async throws {
        func result(_ old: String, _ new: String) async throws -> [ContentL2Failure.Reason] {
            let rows =
                "<sheetData><row r=\"1\">\(old)<c r=\"B1\"><f t=\"shared\" si=\"0\"/><v>1</v></c></row></sheetData>"
            let parts = parts(rows, [])
            var copy = parts
            copy[4].data = Array(String(decoding: parts[4].data, as: UTF8.self).replacing(old, with: new).utf8)
            let address = try #require(CellAddress(row: 1, column: 1))
            let edit = ContentEdit(
                part: PartName(zipEntryName: "xl/worksheets/sheet1.xml"), site: .cell(address, .formula),
                operation: .remove)
            let fix = ContentFix(id: FixID(.badAddress, 1), place: .workbook, loss: .data, edits: [edit])
            let books = try PairFiles.books(parts, copy)
            return try await ContentL2.check(try await withTrueLines([fix], in: books), in: books).failures.map(
                \.reason)
        }
        let main = "<c r=\"A1\"><f t=\"shared\" si=\"0\" ref=\"A1:B1\">$f5a$5</f><v>1</v></c>"
        #expect(try await result(main, "<c r=\"A1\"><v>1</v></c>").contains(.orphanGroup))
        // it was an orphan before
        let plain = "<c r=\"A1\"><f>$f5a$5</f><v>1</v></c>"
        #expect(try await result(plain, "<c r=\"A1\"><v>1</v></c>") == [])
    }

    /// The drawing is gone from the sheet, its relationship is not; and the other way round.
    @Test func orphanRelationships() async throws {
        let link = "<Relationship Id=\"rId1\" Type=\"\(Self.office)/drawing\" Target=\"../drawings/drawing1.xml\"/>"
        let list = PackagePart(
            "xl/worksheets/_rels/sheet1.xml.rels",
            "<Relationships xmlns=\"\(Self.package)/relationships\">\(link)</Relationships>")
        let parts = parts(
            "<sheetData/><drawing r:id=\"rId1\"/>", [list, PackagePart("xl/drawings/drawing1.xml", "<a/>")])
        func result(_ part: Int, _ old: String, _ path: [NodeStep]) async throws -> [ContentL2Failure.Reason] {
            var copy = parts
            copy[part].data = Array(String(decoding: parts[part].data, as: UTF8.self).replacing(old, with: "").utf8)
            let edit = ContentEdit(
                part: PartName(zipEntryName: parts[part].name), site: .node(path), operation: .remove)
            let fix = ContentFix(id: FixID(.emptyList, 1), place: .workbook, loss: .data, edits: [edit])
            let books = try PairFiles.books(parts, copy)
            return try await ContentL2.check(try await withTrueLines([fix], in: books), in: books).failures.map(
                \.reason)
        }
        #expect(try await result(4, "<drawing r:id=\"rId1\"/>", [step("drawing", 1)]).contains(.undeclared))
        #expect(try await result(5, link, [step("Relationship", 0)]).contains(.undeclared))
    }
}
