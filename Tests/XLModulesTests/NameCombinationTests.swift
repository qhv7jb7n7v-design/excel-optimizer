import Foundation
import Testing
import XLCore
import XLModules
import XLPackage

// T21 (design 4.2, sections 5.4 and 14): NAME-001 and LINK-001 with every other operation of 0.4 on one book, and
// books made to be slow.

private let groups = NameGroup.allCases.map(NameOptimizer.opportunityID)
private let links = OpportunityID(rawValue: "LINK-001")
private let sheetRules = ["META-001.printerSettings", "RANGE-001", "RANGE-002", "RANGE-003"]
    .map(OpportunityID.init(rawValue:))
private let others = sheetRules + ["PKG-001", "PKG-003"].map(OpportunityID.init(rawValue:))

private func subsets(_ ids: [OpportunityID]) -> [Set<OpportunityID>] {
    (0..<(1 << ids.count)).map { bits in Set(ids.indices.filter { bits & 1 << $0 != 0 }.map { ids[$0] }) }
}

/// Two sheets where all the rules meet: a tail of styled cells, rows and columns, copies of conditional formats with
/// link numbers, printer settings, a shape and a calculation chain; five links and names of all four groups, some held
/// only by names of another group, some links only by names.
private let builder = """
    import os, sys
    sys.path.insert(0, sys.argv[1] + "/fixtures")
    import make_name001_fixtures as M
    import make_range001_fixtures as F
    import make_range003_fixtures as G
    cell, row, rule, cf, dn = F.cell, F.row, G.rule, G.cf, M.dn
    styled = lambda r, s, *cells: row(r, list(cells), f' s="{s}" customFormat="1"')
    data = lambda formula: [row(r, [cell(f"A{r}", v=r), cell(f"B{r}", v=r * 2), cell(f"C{r}", f=formula, v=r)])
                            for r in range(1, 6)]
    printer = lambda n: ("rId1", F.NSR_T + "/printerSettings", f"../printerSettings/printerSettings{n}.bin")
    far = "A1&gt;[5]Data!$A$1"
    rules = (cf("B1:B5", rule(1, "B1&gt;2")) + cf("C1:C5", rule(2, "C1&gt;2"))
             + cf("A1:A5", rule(3, far, dxf=1)) + cf("A1:A5", rule(4, far, dxf=1)))
    setup = '<pageSetup paperSize="9" r:id="rId1"/>'
    first = F.sheet_xml(
        data("[4]Data!A1+[5]Data!A1+Live") + [
            row(6, [cell("A6", s=1), cell("D6", s=2), cell("E6", s=3)]),
            styled(7, 2, cell("A7", s=2), cell("B7", s=1)), styled(8, 1), row(9, [cell("A9", s=2)]),
            styled(10, 3), styled(12, 2)],
        dimension="A1:E12", cols=[(6, 8, 1), (10, 10, 3)], after=rules + setup + '<drawing r:id="rId2"/>')
    second = F.sheet_xml(
        data("SUM('[5]My Data:Last'!A1)") + [styled(6, 1, cell("A6", s=1)), row(20, [cell("C20", s=2)])],
        dimension="A1:C20", cols=[(4, 4, 2)],
        after=cf("A1:A5", rule(1, "A1=1")) + cf("B1:B5", rule(2, "B1=1")) + setup)
    names = (dn("Bad", "#REF!") + dn("BadHeld", "#REF!") + dn("Far", "[1]Data!$A$1") + dn("FarHeld", "[2]Data!$A$1")
             + dn("Plain", "FarHeld+1") + dn("Deep", "BadHeld+1", hidden=1) + dn("Live", "[4]Data!$A$1"))
    drawing = (F.XML + '<xdr:wsDr xmlns:xdr="http://schemas.openxmlformats.org/drawingml/2006/spreadsheetDrawing">'
               '<xdr:absoluteAnchor><xdr:pos x="0" y="0"/><xdr:ext cx="1" cy="1"/><xdr:sp macro="[5]!Run" textlink="">'
               "</xdr:sp><xdr:clientData/></xdr:absoluteAnchor></xdr:wsDr>")
    chain = F.XML + f'<calcChain xmlns="{F.NS_T}"><c r="C1" i="1"/></calcChain>'
    parts = M.book(
        [first, second], names, links=5, more_rels=[("rIdC", M.RT + "calcChain", "calcChain.xml")],
        sheet_rels={0: [printer(1), ("rId2", M.RT + "drawing", "../drawings/drawing1.xml")], 1: [printer(2)]},
        extra_parts={
            **{f"xl/printerSettings/printerSettings{n}.bin": (F.CT + "printerSettings", "settings" * 40) for n in (1, 2)},
            "xl/drawings/drawing1.xml": (M.CT_DRAWING, drawing), "xl/calcChain.xml": (F.CT + "calcChain+xml", chain)})
    parts["xl/styles.xml"] = parts["xl/styles.xml"].replace("</styleSheet>", G.DXFS + "</styleSheet>")
    F.write(os.path.dirname(sys.argv[2]), os.path.basename(sys.argv[2]), parts)
    """

/// A chart with a text box drawn on it that shows a cell of the second of two books; nothing uses the first.
private let chartShapeBuilder = """
    import os, sys
    sys.path.insert(0, sys.argv[1] + "/fixtures")
    import make_name001_fixtures as M
    import make_range001_fixtures as F
    ns = "http://schemas.openxmlformats.org/drawingml/2006/"
    a, c = f'xmlns:a="{ns}main"', f'xmlns:c="{ns}chart"'
    box = "<a:xfrm><a:off x='0' y='0'/><a:ext cx='900000' cy='300000'/></a:xfrm><a:prstGeom prst='rect'><a:avLst/></a:prstGeom>"
    drawing = (F.XML + f'<xdr:wsDr xmlns:xdr="{ns}spreadsheetDrawing" {a}><xdr:twoCellAnchor><xdr:from><xdr:col>4</xdr:col>'
               "<xdr:colOff>0</xdr:colOff><xdr:row>1</xdr:row><xdr:rowOff>0</xdr:rowOff></xdr:from><xdr:to><xdr:col>11</xdr:col>"
               "<xdr:colOff>0</xdr:colOff><xdr:row>16</xdr:row><xdr:rowOff>0</xdr:rowOff></xdr:to><xdr:graphicFrame macro=''>"
               "<xdr:nvGraphicFramePr><xdr:cNvPr id='2' name='Chart 1'/><xdr:cNvGraphicFramePr/></xdr:nvGraphicFramePr>"
               "<xdr:xfrm><a:off x='0' y='0'/><a:ext cx='0' cy='0'/></xdr:xfrm><a:graphic>"
               f"<a:graphicData uri='{ns}chart'><c:chart {c} xmlns:r='{F.NSR_T}' r:id='rId1'/></a:graphicData></a:graphic>"
               "</xdr:graphicFrame><xdr:clientData/></xdr:twoCellAnchor></xdr:wsDr>")
    chart = (F.XML + f"<c:chartSpace {c} {a} xmlns:r='{F.NSR_T}'><c:chart><c:plotArea><c:layout/><c:barChart><c:barDir val='col'/>"
             "<c:grouping val='clustered'/><c:ser><c:idx val='0'/><c:order val='0'/><c:val><c:numRef><c:f>Sheet1!$A$1:$A$3</c:f>"
             "</c:numRef></c:val></c:ser><c:axId val='1'/><c:axId val='2'/></c:barChart><c:catAx><c:axId val='1'/><c:scaling>"
             "<c:orientation val='minMax'/></c:scaling><c:delete val='0'/><c:axPos val='b'/><c:crossAx val='2'/></c:catAx>"
             "<c:valAx><c:axId val='2'/><c:scaling><c:orientation val='minMax'/></c:scaling><c:delete val='0'/>"
             "<c:axPos val='l'/><c:crossAx val='1'/></c:valAx></c:plotArea></c:chart><c:userShapes r:id='rId1'/></c:chartSpace>")
    shapes = (F.XML + f"<c:userShapes {c} {a}><cdr:relSizeAnchor xmlns:cdr='{ns}chartDrawing'><cdr:from><cdr:x>0.1</cdr:x>"
              "<cdr:y>0.1</cdr:y></cdr:from><cdr:to><cdr:x>0.5</cdr:x><cdr:y>0.3</cdr:y></cdr:to>"
              "<cdr:sp macro='' textlink='[2]Data!$A$1'><cdr:nvSpPr><cdr:cNvPr id='2' name='TextBox 1'/><cdr:cNvSpPr txBox='1'/>"
              f"</cdr:nvSpPr><cdr:spPr>{box}</cdr:spPr><cdr:txBody><a:bodyPr/><a:lstStyle/><a:p><a:r><a:rPr lang='en-US'/>"
              "<a:t>2</a:t></a:r></a:p></cdr:txBody></cdr:sp></cdr:relSizeAnchor></c:userShapes>")
    sheet = F.sheet_xml([F.row(r, [F.cell(f"A{r}", v=r)]) for r in (1, 2, 3)], after='<drawing r:id="rId1"/>')
    parts = M.book([sheet], links=2, sheet_rels={0: [("rId1", M.RT + "drawing", "../drawings/drawing1.xml")]}, extra_parts={
        "xl/drawings/drawing1.xml": (M.CT_DRAWING, drawing),
        "xl/drawings/_rels/drawing1.xml.rels": (None, F.rels([("rId1", M.RT + "chart", "../charts/chart1.xml")])),
        "xl/charts/chart1.xml": ("application/vnd.openxmlformats-officedocument.drawingml.chart+xml", chart),
        "xl/charts/_rels/chart1.xml.rels": (None, F.rels([("rId1", M.RT + "chartUserShapes", "../drawings/drawing2.xml")])),
        "xl/drawings/drawing2.xml": ("application/vnd.openxmlformats-officedocument.drawingml.chartshapes+xml", shapes)})
    F.write(os.path.dirname(sys.argv[2]), os.path.basename(sys.argv[2]), parts)
    """

private func withCombinedBook(_ body: (URL, URL) async throws -> Void) async throws {
    try await inTemporaryFolder { folder in
        let book = folder.appending(path: "combined.xlsx")
        try #require(BookReference.run(builder, [book.path]) != nil, "the book was not built")
        try await body(book, folder)
    }
}

@Suite struct NameCombinationTests {
    /// The shapes of a chart are no unknown place: their numbers move like those of the shapes of a sheet.
    @Test(.enabled(if: BookReference.isAvailable, "python3 is not available"))
    func aShapeOnAChartFollowsItsLink() async throws {
        try await inTemporaryFolder { folder in
            let book = folder.appending(path: "shapes.xlsx")
            try #require(BookReference.run(chartShapeBuilder, [book.path]) != nil, "the book was not built")
            let source = try await RangeSource(book, optimizers: ModuleCatalog.optimizers04)
            let copy = folder.appending(path: "copy.xlsx")
            let report = try await source.write([links], to: copy)
            #expect(report.l1.passed && report.l2?.passed == true)
            let gate = try await RangeSource(copy).gate
            let stream = try #require(gate.package).stream(PartName(rawValue: "/xl/drawings/drawing2.xml"))
            var bytes = [UInt8](repeating: 0, count: 1 << 16)
            let count = try bytes.withUnsafeMutableBytes { try stream.read(into: $0) }
            #expect(String(decoding: bytes[..<count], as: UTF8.self).contains("textlink='[1]Data!$A$1'"))
        }
    }

    /// Every choice of the groups, with and without the links: alone, with the rule of the conditional formats, and
    /// with everything else.
    @Test(.enabled(if: BookReference.isAvailable, "python3 is not available"))
    func everyChoiceOfNamesWithTheOtherRules() async throws {
        try await withCombinedBook { book, folder in
            let source = try await RangeSource(book, optimizers: ModuleCatalog.optimizers04)
            try #require(Set(source.opportunities.map(\.id)) == Set(groups + [links] + others), "\(source.offered)")
            let dryRun = try DryRun(
                source: source.gate, planner: Planner(policy: source.gate.policy, opportunities: source.opportunities))

            var selections: [Set<OpportunityID>] = []
            for names in subsets(groups + [links]) {
                for more in [[], [sheetRules[3]], others] where !(names.isEmpty && more.isEmpty) {
                    selections.append(names.union(more))
                }
            }
            // the rules of the sheets one by one, with all names and links
            for one in others { selections.append(Set(groups + [links, one])) }

            let jobs = selections.enumerated().map { BookReference.job(book, $1, "\($0)", in: folder) }
            let reference = try #require(try await BookReference.parts(jobs, selections), "a reference script failed")
            // the choices of names give different copies, or they would prove little
            #expect(Set(reference.answers.map { "\($0.names) \($0.links)" }).count >= 20)

            for (number, selection) in selections.enumerated() {
                let label = "\(selection.map(\.rawValue).sorted())"
                let copy = folder.appending(path: "\(number).xlsx")
                let report = try await source.write(selection, to: copy)
                #expect(report.l1.passed && report.l2?.passed != false, "\(label)")
                #expect(differingParts(try await partDigests(copy), reference.parts[number]) == [], "\(label)")

                let estimate = try await dryRun.estimate(selection: selection)
                #expect(estimate.resultSize == report.resultSize && estimate.parts == report.parts, "\(label)")
                #expect(estimate.savings == report.savings && estimate.overhead == report.overhead, "\(label)")

                try await optimizeAgain(copy, selection, label, in: folder)
            }
            print("T21 combinations: \(selections.count) copies")
        }
    }

    /// Doing it in two steps gives what one step gives, whichever half goes first.
    @Test(.enabled(if: BookReference.isAvailable, "python3 is not available"))
    func namesAndSheetsInTwoSteps() async throws {
        try await withCombinedBook { book, folder in
            let names = Set(groups + [links])
            let source = try await RangeSource(book, optimizers: ModuleCatalog.optimizers04)
            let whole = folder.appending(path: "whole.xlsx")
            _ = try await source.write(names.union(others), to: whole)
            let expected = try await partDigests(whole)
            for (number, halves) in [(names, Set(others)), (Set(others), names)].enumerated() {
                let first = folder.appending(path: "first-\(number).xlsx")
                let second = folder.appending(path: "second-\(number).xlsx")
                _ = try await source.write(halves.0, to: first)
                let middle = try await RangeSource(first, optimizers: ModuleCatalog.optimizers04)
                let left = halves.1.intersection(middle.opportunities.map(\.id))
                let report = try await middle.write(left, to: second)
                #expect(report.l1.passed && report.l2?.passed == true)
                #expect(differingParts(try await partDigests(second), expected) == [], "\(number)")
            }
        }
    }

    /// The order the catalog holds the optimizers in decides the order of the offers only: the plan of every selection
    /// and the bytes of the copy are the same.
    @Test(.enabled(if: BookReference.isAvailable, "python3 is not available"))
    func theOrderOfTheCatalogChangesNothing() async throws {
        try await withCombinedBook { book, folder in
            let catalog = ModuleCatalog.optimizers04
            let count = catalog.count
            // every module first and last once, every pair of neighbours in both orders
            let turned = (0..<count).map { start in (0..<count).map { (start + $0) % count } }
            let swapped = (1..<count).map { place in
                var order = Array(0..<count)
                order.swapAt(place - 1, place)
                return order
            }
            let first = try await RangeSource(book, optimizers: catalog)
            let planner = try Planner(policy: first.gate.policy, opportunities: first.opportunities)
            let selections = subsets(first.opportunities.map(\.id)).filter { !$0.isEmpty }
            #expect(selections.count == 2047)
            let plans = try selections.map { try planner.plan(selection: $0) }
            let all = Set(first.opportunities.map(\.id))
            let target = folder.appending(path: "first.xlsx")
            _ = try await first.write(all, to: target)
            let bytes = try Data(contentsOf: target)

            for (number, order) in (turned + turned.map { $0.reversed() } + swapped).enumerated() {
                let source = try await RangeSource(book, optimizers: order.map { catalog[$0] })
                let other = try Planner(policy: source.gate.policy, opportunities: source.opportunities)
                // all of them for a few orders, a part of them, another each time, for the rest
                let step = number.isMultiple(of: 8) ? 1 : 31
                for index in stride(from: number % step, to: selections.count, by: step) {
                    let plan = try other.plan(selection: selections[index])
                    #expect(plan == plans[index], "\(order) \(selections[index])")
                }
                let copy = folder.appending(path: "order-\(number).xlsx")
                _ = try await source.write(all, to: copy)
                #expect(try Data(contentsOf: copy) == bytes, "\(order)")
            }
        }
    }
}

// MARK: - books made to be slow

/// A book of one sheet with as many names, links and overrides as asked for.
private struct HeavyBook {
    var names: [String] = []
    var links = 0
    var formulas: [String] = []
    /// Types of parts the book has: one `Override` each, on top of the links.
    var extraParts = 0

    private static let schemas = "http://schemas.openxmlformats.org/"
    private static let office = schemas + "officeDocument/2006/relationships"
    private static let types = "application/vnd.openxmlformats-officedocument.spreadsheetml."

    func write(to url: URL) throws {
        var parts = smallWorkbook()
        let main = Self.schemas + "spreadsheetml/2006/main"
        let numbers = Array(1...max(links, 1)).prefix(links)
        let rows = formulas.enumerated().map { "<row r=\"\($0 + 1)\"><c r=\"A\($0 + 1)\"><f>\($1)</f></c></row>" }
        let overrides =
            numbers.map {
                "<Override PartName=\"/xl/externalLinks/externalLink\($0).xml\" "
                    + "ContentType=\"\(Self.types)externalLink+xml\"/>"
            }
            + (0..<extraParts).map { "<Override PartName=\"/extra/p\($0).xml\" ContentType=\"application/xml\"/>" }
        let relationships = numbers.map {
            "<Relationship Id=\"l\($0)\" Type=\"\(Self.office)/externalLink\" "
                + "Target=\"externalLinks/externalLink\($0).xml\"/>"
        }
        let references = numbers.map { "<externalReference r:id=\"l\($0)\"/>" }.joined()
        let list = names.isEmpty ? "" : "<definedNames>\(names.joined())</definedNames>"
        for index in parts.indices {
            func edit(_ marker: String, _ text: String) {
                let old = String(decoding: parts[index].data, as: UTF8.self)
                parts[index].data = Array(old.replacing(marker, with: text + marker).utf8)
            }
            switch parts[index].name {
            case "[Content_Types].xml": edit("</Types>", overrides.joined())
            case "xl/_rels/workbook.xml.rels": edit("</Relationships>", relationships.joined())
            case "xl/workbook.xml":
                edit(
                    "</workbook>",
                    (links > 0 ? "<externalReferences>\(references)</externalReferences>" : "") + list)
            case "xl/worksheets/sheet1.xml":
                parts[index].data = Array(
                    "<worksheet xmlns=\"\(main)\"><sheetData>\(rows.joined())</sheetData></worksheet>".utf8)
            default: break
            }
        }
        parts += numbers.map {
            PackagePart(
                "xl/externalLinks/externalLink\($0).xml",
                "<externalLink xmlns=\"\(main)\"><externalBook/></externalLink>")
        }
        parts += (0..<extraParts).map { PackagePart("extra/p\($0).xml", "<a/>") }
        try Data(zip(parts)).write(to: url)
    }
}

/// Synthetic only: the books of the review stay outside the repository.
@Suite(.serialized) struct HeavyNamesTests {
    /// Every operation the catalog offers for the book, written with L1 and L2.
    private func optimize(
        _ book: HeavyBook, within limit: Double, _ check: (BookOutcome?, Set<String>) throws -> Void
    ) async throws {
        try await inTemporaryFolder { folder in
            let url = folder.appending(path: "heavy.xlsx")
            try book.write(to: url)
            let start = ContinuousClock.now
            let source = try await RangeSource(url, optimizers: ModuleCatalog.optimizers04)
            let selection = Set(source.opportunities.map(\.id))
            let report = try await source.write(selection, to: folder.appending(path: "copy.xlsx"))
            let spent = ContinuousClock.now - start
            #expect(report.l1.passed && report.l2?.passed != false)
            #expect(spent < timeLimit(limit), "\(spent)")
            try check(try source.plan(selection).book, Set(source.offered))
            print("T21 heavy: \(spent)")
        }
    }

    @Test func aCircleOf200000Names() async throws {
        let count = 200_000
        let names = (0..<count).map { NamesBook.name("n\($0)_", "n\(($0 + 1) % count)_+1") }
        try await optimize(HeavyBook(names: names, formulas: ["1"]), within: 300) { book, _ in
            #expect(book?.removedNames.count == count)
        }
    }

    /// A cell needs one name, and that one needs all the others.
    @Test func oneNameMentionsAll() async throws {
        let count = 100_000
        let all = (0..<count).map { "n\($0)_" }.joined(separator: "+")
        let names = (0..<count).map { NamesBook.name("n\($0)_", "1") } + [NamesBook.name("All", all)]
        try await optimize(HeavyBook(names: names, formulas: ["All"]), within: 300) { book, offered in
            #expect(book == nil && !offered.contains { $0.hasPrefix("NAME-") })
        }
    }

    /// One link goes, and thousands of numbers move in every formula.
    @Test func thousandsOfNumbersInAFormula() async throws {
        let formula = (2...400).flatMap { link in (1...20).map { "[\(link)]D!A\($0)" } }.joined(separator: "+")
        try await optimize(
            HeavyBook(links: 400, formulas: Array(repeating: formula, count: 5)), within: 300
        ) { book, _ in
            #expect(book?.removedLinks == [1])
        }
    }

    @Test func manyOverridesAndLinks() async throws {
        try await optimize(
            HeavyBook(links: 1_000, formulas: ["[1000]D!A1"], extraParts: 3_000), within: 300
        ) { book, _ in
            #expect(book?.removedLinks.count == 999)
        }
    }
}
