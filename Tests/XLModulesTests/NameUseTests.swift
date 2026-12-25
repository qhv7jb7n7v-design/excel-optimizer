import Foundation
import Testing

@testable import XLCore
@testable import XLModules
@testable import XLPackage

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private let openPolicy = FormatPolicy(
    verdict: .spreadsheet, canAnalyze: true, writeScope: .full, writeBlockers: [], writeConfirmations: [])

/// A book opened for real, with what `BookUse` says about it.
private struct Opened {
    let context: AnalysisContext
    let package: any ReadOnlyPackage
    let use: BookUse?

    init(_ url: URL) async throws {
        let gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
        context = try #require(gate.context)
        package = try #require(gate.package)
        use = try await BookUse.load(from: package, context: context)
    }

    /// The plan of these groups together with the links.
    func plan(_ groups: [NameGroup] = NameGroup.allCases) throws -> ExecutionPlan {
        let basis = try #require(use?.basis)
        func opportunity(_ id: String, _ part: BookChangePart) -> OptimizationOpportunity {
            OptimizationOpportunity(
                id: OpportunityID(rawValue: id), risk: .medium, confirmations: [.definedNameRemoval],
                changeSet: ChangeSet([], book: BookChange(basis: basis, part: part)))
        }
        let all = groups.map { opportunity("names\($0.rawValue)", .names($0)) } + [opportunity("links", .links)]
        return try Planner(policy: openPolicy, opportunities: all).plan(selection: Set(all.map(\.id)))
    }

    /// The names as the reference spells them: `Name` or `2!Name`, by index.
    func spellings() throws -> [String] {
        var result: [String] = []
        let workbook = try #require(use?.workbook)
        _ = try withoutActuallyEscaping(
            { (name: NameTable.Definition) in
                result.append(name.localSheetId.map { "\($0)!\(name.name)" } ?? name.name)
            }, do: { try NameTable.read(package.stream(workbook), limits: ReadLimits(), each: $0) })
        return result
    }
}

private func numbers(_ action: PartAction) -> LinkNumbers? {
    switch action {
    case .editFormulas(let edit): edit.numbers
    case .editSheet(let edit): edit.numbers
    default: nil
    }
}

@Suite struct NameUseFixtureTests {
    /// Groups, names left because others need them, links, new numbers, obstacles and warnings, all as in the reference.
    @Test func fixtures() async throws {
        var compared = 0
        for card in ["NAME-001", "LINK-001"] {
            for (file, expected) in try expectations(card) {
                let name = "\(card)/\(file)"
                let expected = try #require(expected.object)
                func strings(_ key: String) -> [String] { expected[key]?.array?.compactMap(\.string) ?? [] }
                compared += 1

                let book = try await Opened(Fixtures.url(name))
                let use = try #require(book.use, "\(name)")
                let blockers = use.obstacles.map(\.rawValue) + book.context.policy.writeBlockers.map(\.rawValue)
                #expect(blockers.sorted() == strings("blockers").sorted(), "\(name)")
                guard strings("blockers").isEmpty else {
                    #expect(use.basis == nil && !strings("blockers").isEmpty, "\(name)")
                    continue
                }
                let groups = NameGroup.allCases.filter { group in
                    expected["groups"] == nil || strings("groups").contains("\(group)")
                }
                let plan = try book.plan(groups)
                let outcome = try #require(plan.book)
                let spellings = try book.spellings()
                let removed = Set(outcome.removedNames.map(Int.init))
                #expect(removed.map { spellings[$0] }.sorted() == strings("removedNames").sorted(), "\(name)")
                // with every group ticked the names in use, else those ticked that a left name needs
                let kept =
                    expected["groups"] == nil
                    ? spellings.indices.filter { !removed.contains($0) }
                    : try #require(use.basis).candidates.filter { groups.contains($0.group) }.map { Int($0.index) }
                        .filter { !removed.contains($0) }
                #expect(kept.map { spellings[$0] }.sorted() == strings("keptNames").sorted(), "\(name)")

                let links = expected["removedLinks"]?.array?.compactMap(\.int) ?? []
                #expect(outcome.removedLinks.map(Int.init) == links, "\(name)")
                let moves = expected["renumber"]?.object?.compactMapValues(\.int) ?? [:]
                for change in plan.changes {
                    guard let numbers = numbers(change.action) else { continue }
                    #expect(
                        Dictionary(uniqueKeysWithValues: numbers.moves.map { ("\($0.old)", Int($0.new)) }) == moves,
                        "\(name)")
                }
                var warnings = use.warnings.map(\.rawValue)
                if let refusal = outcome.linkRefusal { warnings.append(refusal.rawValue) }
                #expect(warnings.sorted() == strings("warnings").sorted(), "\(name)")

                // the counts of the basis are those the cutter finds
                for change in plan.changes {
                    guard case .editFormulas(let edit) = change.action else { continue }
                    let source = try book.package.stream(change.part)
                    #expect(throws: Never.self, "\(name) \(change.part.rawValue)") {
                        try FormulaPartCutter.locate(edit, in: source, limits: ReadLimits())
                    }
                }
            }
        }
        #expect(compared == 87)
    }

    @Test func namesLeftForOthers() async throws {
        let book = try await Opened(Fixtures.url("NAME-001/pos_groups_left_holds.xlsx"))
        let outcome = try #require(try book.plan([.broken, .external]).book)
        #expect(outcome.groups.reduce(0) { $0 + $1.held } > 0)
        #expect(try #require(try book.plan().book).groups.allSatisfy { $0.held == 0 })
    }

    @Test func aBookWithoutNamesAndLinks() async throws {
        #expect(try await Opened(Fixtures.url("RANGE-003/excel_cf_base.xlsx")).use == nil)
    }
}

// MARK: - books made here

private let schemas = "http://schemas.openxmlformats.org/"
private let main = schemas + "spreadsheetml/2006/main"
private let office = schemas + "officeDocument/2006/relationships"

private final class SlowBytes: ByteSource {
    private var rest: ArraySlice<UInt8>
    init(_ bytes: [UInt8]) { rest = bytes[...] }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
        let count = min(3, rest.count, buffer.count)
        for index in 0..<count { buffer[index] = rest.removeFirst() }
        return count
    }
}

private let settingsType = "application/vnd.openxmlformats-officedocument.spreadsheetml.printerSettings"

private struct Book {
    var names = ""
    var links = 0
    var sheet = ""
    /// Path, relationship type, XML; each is a part of the workbook.
    var parts: [(path: String, type: String, text: String)] = []
    /// Path in the package, XML; the workbook has a relationship `customXml` to each.
    var data: [(path: String, text: String)] = []
    var relationships = ""
    var overrides = ""
    var inWorkbook = ""
    /// After the sheet `S`.
    var sheets = ""
    /// Whether the other parts are written in UTF-16.
    var isUTF16 = false

    func open() async throws -> Opened {
        func relationship(_ id: String, _ type: String, _ target: String) -> String {
            "<Relationship Id=\"\(id)\" Type=\"\(office)/\(type)\" Target=\"\(target)\"/>"
        }
        func list(_ items: String) -> String {
            "<Relationships xmlns=\"\(schemas)package/2006/relationships\">\(items)</Relationships>"
        }
        var files: [PackagePart] = []
        var overrides = overrides
        var own = relationship("s1", "worksheet", "worksheets/sheet1.xml") + relationships
        for (index, part) in parts.enumerated() {
            own += relationship("p\(index)", part.type, part.path)
            let utf16: [UInt8] = [0xFF, 0xFE] + part.text.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
            files.append(PackagePart("xl/\(part.path)", bytes: isUTF16 ? utf16 : Array(part.text.utf8)))
        }
        for (index, part) in data.enumerated() {
            own += relationship("d\(index)", "customXml", "/" + part.path)
            files.append(PackagePart(part.path, part.text))
        }
        for link in 0..<links {
            own += relationship("l\(link)", "externalLink", "externalLinks/externalLink\(link).xml")
            files.append(
                PackagePart(
                    "xl/externalLinks/externalLink\(link).xml",
                    "<externalLink xmlns=\"\(main)\"><externalBook/></externalLink>"))
            overrides += "<Override PartName=\"/xl/externalLinks/externalLink\(link).xml\" ContentType=\"x/link+xml\"/>"
        }
        let references = (0..<links).map { "<externalReference r:id=\"l\($0)\"/>" }.joined()
        files += [
            PackagePart(
                "[Content_Types].xml",
                "<Types xmlns=\"\(schemas)package/2006/content-types\">"
                    + "<Default Extension=\"xml\" ContentType=\"application/xml\"/>"
                    + "<Default Extension=\"vml\" "
                    + "ContentType=\"application/vnd.openxmlformats-officedocument.vmlDrawing\"/>"
                    + "<Default Extension=\"rels\" "
                    + "ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/>"
                    + "<Override PartName=\"/xl/workbook.xml\" "
                    + "ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml\"/>"
                    + overrides + "</Types>"),
            PackagePart("_rels/.rels", list(relationship("r1", "officeDocument", "xl/workbook.xml"))),
            PackagePart(
                "xl/workbook.xml",
                "<workbook xmlns=\"\(main)\" xmlns:r=\"\(office)\">"
                    + "<sheets><sheet name=\"S\" sheetId=\"1\" r:id=\"s1\"/>\(sheets)</sheets>"
                    + (links > 0 ? "<externalReferences>\(references)</externalReferences>" : "")
                    + (names.isEmpty ? "" : "<definedNames>\(names)</definedNames>") + inWorkbook + "</workbook>"),
            PackagePart("xl/_rels/workbook.xml.rels", list(own)),
            PackagePart(
                "xl/worksheets/sheet1.xml",
                "<worksheet xmlns=\"\(main)\"><sheetData><row r=\"1\"><c r=\"A1\">\(sheet)</c></row></sheetData></worksheet>"
            ),
        ]
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).xlsx")
        try Data(zip(files)).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        return try await Opened(url)
    }
}

private func name(_ name: String, _ body: String, _ attributes: String = "") -> String {
    "<definedName name=\"\(name)\"\(attributes.isEmpty ? "" : " " + attributes)>\(body)</definedName>"
}

/// The reason `Rate` stays in a book with this part; nil: it may go.
private func reason(_ path: String, _ text: String) async throws -> NameUse.Reason? {
    let book = try await Book(names: name("Rate", "1"), parts: [(path, "chart", text)]).open()
    return try #require(book.use?.names).reasons[0]
}

@Suite struct UseScannerTests {
    /// Which parts are silent is said by their root, not by their name.
    @Test func theRootOfAPartSaysWhatItIs() async throws {
        let chart = "<c:chartSpace xmlns:c=\"\(schemas)drawingml/2006/chart\"><c:f>Rate</c:f></c:chartSpace>"
        #expect(try await reason("charts/chart1.xml", chart) == .mentioned)
        #expect(try await reason("theme/theme1.xml", chart) == .mentioned)
        #expect(
            try await reason("styles.xml", "<styleSheet xmlns=\"\(main)\"><x a=\"Rate\">Rate</x></styleSheet>") == nil)
        #expect(try await reason("some.xml", "<comments xmlns=\"\(main)\"><t>Rate</t></comments>") == nil)
        #expect(try await reason("new.xml", "<x xmlns=\"urn:new\">a (Rate)</x>") == .mentioned)
        #expect(try await reason("new.xml", "<x xmlns=\"urn:Rate\" xmlns:Rate=\"urn:x\"/>") == nil)
    }

    @Test(arguments: [
        ("<table xmlns=\"M\"><tableColumns><tableColumn id=\"1\" name=\"Rate\"/></tableColumns></table>", false),
        (
            "<table xmlns=\"M\"><tableColumns><tableColumn name=\"a\" totalsRowLabel=\"Rate\"/></tableColumns></table>",
            true
        ),
        (
            "<table xmlns=\"M\"><tableColumns><tableColumn name=\"Rate\"><calculatedColumnFormula>Rate*2"
                + "</calculatedColumnFormula></tableColumn></tableColumns></table>", true
        ),
        ("<table xmlns=\"M\" name=\"Rate\"/>", true),
        ("<queryTable xmlns=\"M\" name=\"q\"><queryTableField name=\"Rate\"/></queryTable>", false),
        ("<pivotCacheDefinition xmlns=\"M\"><cacheField name=\"Rate\"/></pivotCacheDefinition>", false),
        ("<pivotCacheDefinition xmlns=\"M\"><cacheField name=\"x\" formula=\"Rate+1\"/></pivotCacheDefinition>", true),
        ("<pivotCacheDefinition xmlns=\"M\"><worksheetSource name=\"Rate\"/></pivotCacheDefinition>", true),
    ])
    func headings(text: String, isMentioned: Bool) async throws {
        let text = text.replacing("\"M\"", with: "\"\(main)\"")
        #expect(try await reason("tables/table1.xml", text) == (isMentioned ? .mentioned : nil))
    }

    @Test func aQueryNamesItsRange() async throws {
        let query = "<queryTable xmlns=\"\(main)\" name=\"My data-1\"/>"
        let book = try await Book(names: name("My_data_1", "S!A1"), parts: [("queryTables/q.xml", "queryTable", query)])
            .open()
        #expect(try #require(book.use?.names).reasons == [.queryTable])
    }

    @Test(arguments: ["#Rate", "#S!Rate", "sheet.xlsx#Rate", "#%52ate"]) func hyperlinks(target: String) async throws {
        let mode = target.hasPrefix("#") ? "" : " TargetMode=\"External\""
        let book = try await Book(
            names: name("Rate", "1"),
            relationships: "<Relationship Id=\"h\" Type=\"\(office)/hyperlink\" Target=\"\(target)\"\(mode)/>"
        ).open()
        #expect(try #require(book.use?.names).reasons == [.mentioned])
    }

    /// Places the list does not have: the link stays and its number must not change.
    @Test(arguments: [
        "<c:chartSpace xmlns:c=\"C\" xmlns:c15=\"http://schemas.microsoft.com/office/drawing/2012/chart\">"
            + "<c15:sqref>[2]Data!A1</c15:sqref></c:chartSpace>",
        "<c:userShapes xmlns:c=\"C\" xmlns:cdr=\"urn:cdr\"><cdr:sp macro=\"[2]!Run\"/></c:userShapes>",
        "<x xmlns=\"\(main)\"><objectPr macro=\"[2]!Run\"/></x>",
        "<c:chartSpace xmlns:c=\"C\"><c:f>&#91;2]Data!A1</c:f></c:chartSpace>",
        "<c:chartSpace xmlns:c=\"C\"><c:f>[2]Data!A1<!-- --></c:f></c:chartSpace>",
        "<c:chartSpace xmlns:c=\"C\"><c:f>[2]Data!A1</c:f><c:x>[2]</c:x></c:chartSpace>",
    ])
    func unknownPlaces(text: String) async throws {
        let text = text.replacing("\"C\"", with: "\"\(schemas)drawingml/2006/chart\"")
        let book = try await Book(links: 3, parts: [("charts/chart1.xml", "chart", text)]).open()
        let links = try #require(book.use?.basis).links
        #expect(links.map(\.isHeld) == [false, true, false])
        #expect(links.map(\.isMovable) == [true, false, true])
        let outcome = try #require(try book.plan().book)
        #expect(outcome.linkRefusal == .linkNumberInUnknownPlace && outcome.removedLinks.isEmpty)
    }

    /// `window [65]` of VML is a colour; the formula of a control is not.
    @Test func numbersInVML() async throws {
        let vml =
            "<xml xmlns:v=\"urn:schemas-microsoft-com:vml\" xmlns:x=\"urn:schemas-microsoft-com:office:excel\">"
            + "<v:shape fillcolor=\"window [1]\"><x:ClientData><x:FmlaRange>[2]Data!A1</x:FmlaRange></x:ClientData>"
            + "</v:shape></xml>"
        let book = try await Book(links: 2, parts: [("drawings/v.vml", "vmlDrawing", vml)]).open()
        let basis = try #require(book.use?.basis)
        #expect(basis.links.map(\.isHeld) == [false, true] && basis.links.allSatisfy(\.isMovable))
        #expect(
            basis.places == [
                NumberedPart(
                    part: PartName(rawValue: "/xl/drawings/v.vml"), isSheet: false,
                    counts: [LinkCount(number: 2, count: 1)])
            ])
        #expect(try #require(try book.plan().book).removedLinks == [1])
    }

    /// It is read, but nothing can be cut in it: names and links stay, and the numbers with them.
    @Test func aPartInUTF16() async throws {
        let chart = "<c:chartSpace xmlns:c=\"\(schemas)drawingml/2006/chart\"><c:f>[2]D!A1+Rate</c:f></c:chartSpace>"
        let book = try await Book(
            names: name("Rate", "1") + name("Free", "1"), links: 2, parts: [("charts/c.xml", "chart", chart)],
            isUTF16: true
        ).open()
        let use = try #require(book.use)
        #expect(use.names?.reasons == [.mentioned, nil] && use.obstacles.isEmpty)
        let links = try #require(use.basis).links
        #expect(links.map(\.isHeld) == [false, true] && links.map(\.isMovable) == [true, false])
    }

    /// Calls are looked for at every byte: a quote in the heading of a column hides none.
    @Test(arguments: ["Tab[5\"]", "Tab['#]", "Tab[[#Data],['[a\"'']]]"])
    func callsBehindAHeading(heading: String) {
        func use(_ formula: String) -> WordUse {
            var names = NameTable.Builder()
            names.add("Rate", localSheetId: nil, isHidden: false, isMacro: false, body: "1")
            let words = WordCollector(WordSearch(names: names.finished(), hasLinks: false))
            words.formula(formula, .plain)
            return words.finish()
        }
        let constant = use("\(heading)&INDIRECT(\"Rate\")")
        #expect(constant.callsIndirect && !constant.computesIndirect && constant.texts.contains(0))
        #expect(use("\(heading)&INDIRECT(\"R\"&\(heading))").computesIndirect)
        #expect(use("\(heading)&HYPERLINK(\"#\"&\(heading))").computesAddress)
        #expect(use("\(heading)&HYPERLINK(\"#Rate\")").texts.contains(0))
    }

    /// The quick look steps over most letters: a function is found at every place, in either case.
    @Test(arguments: ["INDIRECT", "Evaluate", "textRef"])
    func callsAtEveryPlace(function: String) {
        for before in 0..<16 {
            for filler in ["1", "+", "I", "t", "Ж"] {
                let start = String(repeating: filler, count: before) + "+"
                #expect(WordCollector.calls(in: "\(start)\(function)(A1)", isFormula: true).contains(.computesIndirect))
                #expect(WordCollector.calls(in: "\(start)\(function.dropLast())(A1)", isFormula: true).isEmpty)
                #expect(WordCollector.calls(in: "\(start)hyperLink(A1)", isFormula: false) == .computesAddress)
            }
        }
    }

    /// A formula seen before is not searched again, but the numbers of links in it count every time.
    @Test func repeatedFormulas() {
        var names = NameTable.Builder()
        for name in ["Rate", "Ставка"] {
            names.add(name, localSheetId: nil, isHidden: false, isMacro: false, body: "1")
        }
        let words = WordCollector(WordSearch(names: names.finished(), hasLinks: true))
        let plain = "Tab[[#This Row],[Ставка]]+[2]S!A1"
        for _ in 0..<3 { words.formula(plain, .plain) }
        words.formula("Tab[Ставка]+rate", .plain)
        words.formula("[3]S!A1", .plain)
        words.formula("[3]S!A1", .closed)
        // longer than what is remembered, and enough texts to push the first ones out
        let long = String(repeating: "1+", count: 5_000) + "[4]S!A1"
        for _ in 0..<2 { words.formula(long, .plain) }
        for row in 0..<2_000 { words.formula("Tab[[#This Row],[c\(row)]]", .plain) }
        words.formula(plain, .plain)
        let use = words.finish()
        #expect(use.texts.contains(0) && use.texts.contains(1))
        #expect(use.links.held == [2, 3, 4] && use.links.fixed == [3])
        #expect(use.links.counts.map(\.number) == [2, 3, 4] && use.links.counts.map(\.count) == [4, 1, 2])
    }

    /// A-08 asks the same reading for the names it watches: a repeated formula and a repeated heading answer as before.
    @Test func watchedNamesOfRepeatedFormulas() {
        var names = NameTable.Builder()
        for name in ["Rate", "Lost"] {
            names.add(name, localSheetId: nil, isHidden: false, isMacro: false, body: "1")
        }
        let words = WordCollector(WordSearch(names: names.finished(), hasLinks: false), watched: [0b10])
        for _ in 0..<2 {
            #expect(words.formula("Tab[Rate]+1", .plain).mayName == false)
            #expect(words.formula("Tab[Lost]+1", .plain).mayName == true)
            #expect(words.formula("Tab[Lost]+Tab[Rate]", .plain).mayName == true)
            #expect(words.formula("Lost+Tab[Rate]", .plain).mayName == true)
            #expect(words.formula("Lost+Tab[New]+Tab[Rate]", .plain).mayName == true)
            #expect(words.formula("Rate+Tab[New]", .plain).mayName == false)
        }
    }

    /// Names that differ by their first letter, their length or their alphabet from every word before them.
    @Test func wordsOfEveryLength() {
        for length in [1, 2, 62, 63, 64, 65, 200] {
            for letter in ["r", "R", "ж", "Ж", "é"] {
                var names = NameTable.Builder()
                names.add(
                    String(repeating: letter, count: length), localSheetId: nil, isHidden: false, isMacro: false,
                    body: "1")
                let table = names.finished()
                func isFound(_ word: String) -> Bool {
                    let words = WordCollector(WordSearch(names: table, hasLinks: false))
                    words.formula("1+\(word)*2", .plain)
                    return words.finish().texts.contains(0)
                }
                #expect(isFound(String(repeating: letter.lowercased(), count: length)))
                #expect(isFound(String(repeating: letter.uppercased(), count: length)))
                #expect(!isFound(String(repeating: letter, count: length + 1)))
                #expect(!isFound(String(repeating: "q", count: length)))
            }
        }
    }

    /// `CELL` and `GET.` at every distance from the start.
    @Test func formatFunctionsAtEveryPlace() {
        for before in 0..<9 {
            for filler in ["1", "c", "L", "e", "g", "t", "."] {
                let start = String(repeating: filler, count: before) + "+"
                #expect(FormatFormulaTest.mayReadFormat("\(start)Cell(\"format\",A1)"))
                #expect(FormatFormulaTest.mayReadFormat("\(start)GET.cell(1,A1)"))
                #expect(!FormatFormulaTest.mayReadFormat("\(start)CEL(A1)"))
            }
        }
    }

    @Test(arguments: [
        ("#REF!", true, true), ("S!#REF!$A$1", true, true), ("#ref!", false, false), ("#Ref!", false, false),
        ("#REF", false, false), ("", false, false), ("##REF!!", true, true), ("Лист!#REF!", true, true),
        ("#REF!\u{301}", true, false), ("#REF!\u{301}+#REF!", true, true), ("Ж#REF!Ж", true, true),
    ])
    func refErrors(text: String, holds: Bool, isWhole: Bool) {
        #expect(NameBody.holdsRefError(text) == holds && text.utf8.contains("#REF!".utf8) == holds)
        #expect(NameBody.holdsRefError(text, whole: true) == isWhole && text.contains("#REF!") == isWhole)
    }

    @Test(arguments: [
        ("INDIRECT(A1)", true), ("1+Indirect (A1)", true), ("INDIRECT", false), ("", false), ("HyperLink(A1)", true),
        ("Run(A1)", true), ("MAP(A1,_xleta.INDIRECT)", true), ("_xleta.INDIRECT", true), ("S!$A$1", false),
        ("1+\u{A0}INDIRECT\u{A0}(A1)", true), ("_xlfn.InDirect\n(A1)", true),
    ])
    func mayCallAddress(body: String, may: Bool) {
        #expect(NameBody.mayCallAddress(body) == may)
    }

    /// `property/@linkTarget` alone: the name and the value of a property are texts of the user.
    @Test(arguments: [
        ("linkTarget=\"Rate\"", true), ("linkTarget=\"S!Rate\"", true), ("name=\"Rate\"", false), ("pid=\"2\"", false),
    ])
    func customProperties(attribute: String, isMentioned: Bool) async throws {
        let text =
            "<Properties xmlns=\"\(schemas)officeDocument/2006/custom-properties\"><property \(attribute)>"
            + "<x>Rate</x></property></Properties>"
        #expect(try await reason("custom.xml", text) == (isMentioned ? .mentioned : nil))
    }

    /// A heading holds no link; in a part whose numbers change it must not be one of them.
    @Test func numbersInHeadings() async throws {
        func links(_ formula: String) async throws -> [BookLink] {
            let table =
                "<table xmlns=\"\(main)\"><tableColumn name=\"[3]\"><calculatedColumnFormula>\(formula)"
                + "</calculatedColumnFormula></tableColumn></table>"
            return try #require(
                try await Book(links: 3, parts: [("tables/t.xml", "table", table)]).open().use?.basis
            ).links
        }
        #expect(try await links("1").allSatisfy { !$0.isHeld && $0.isMovable })
        let edited = try await links("[2]D!A1")
        #expect(edited.map(\.isHeld) == [false, true, false] && edited.map(\.isMovable) == [true, true, false])
    }

    /// The texts of cells count only when some address is computed, in a cell or in a name in use.
    @Test(arguments: [
        ("<f>HYPERLINK(\"#\"&amp;B1)</f>", "", true), ("<f>HYPERLINK(\"#x\")</f>", "", false),
        ("<f>Go</f>", "B1", true),
        ("<f>1</f>", "B1", false), ("<f>Go</f>", "&quot;#x&quot;", false),
    ])
    func textsOfCells(cell: String, address: String, isRead: Bool) async throws {
        let names = name("Rate", "1") + (address.isEmpty ? "" : name("Go", "HYPERLINK(\(address))"))
        for (text, isNamed) in [
            ("Rate", true), (" S!Rate ", true), ("see #S!Rate", true), ("see Rate", false), ("R<x/>ate", true),
        ] {
            let sheet = "\(cell)</c><c t=\"inlineStr\"><is><t>\(text)</t><rPh><t>Rate</t></rPh></is>"
            let use = try #require(try await Book(names: names, sheet: sheet).open().use)
            #expect(use.names?.reasons[0] == (isRead && isNamed ? .mentioned : nil), "\(text)")
        }
    }

    @Test func aStringPartThatCannotBeRead() async throws {
        let book = try await Book(
            names: name("Rate", "1"), sheet: "<f>HYPERLINK(B1)</f>",
            parts: [("strings.xml", "sharedStrings", "<sst xmlns=\"\(main)\"><si></sst>")]
        ).open()
        #expect(try #require(book.use).obstacles == [.unreadablePart])
    }

    @Test func namesInControls() throws {
        var builder = NameTable.Builder()
        for name in ["Rate", "Ставка", "a", "Free", "Café"] {
            builder.add(name, localSheetId: nil, isHidden: false, isMacro: false, body: "1")
        }
        let table = builder.finished()
        func found(_ bytes: [UInt8]) throws -> [Int] {
            var search = ControlSearch(table)
            #expect(try search.look(in: SlowBytes(bytes)))
            return search.found.sorted()
        }
        func wide(_ text: String) -> [UInt8] { text.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] } }
        #expect(try found(Array("\0xRATEs\0".utf8)) == [0, 2])
        #expect(try found([1] + wide("СТАВКА")) == [1])
        // an accent that is noise after the name, and one that belongs to it
        #expect(try found(wide("ставка\u{306}")) == [1, 2])
        #expect(try found(wide("CAFE\u{301}")) == [2, 4])
        #expect(try found([]) == [] && found([0x61]) == [2])
        // no name is cut where one piece ends and the next begins
        for shift in [0, 1, 3, 9, 12] {
            #expect(try found([UInt8](repeating: 1, count: 1 << 20 - shift) + wide("Ставка") + [1, 1]) == [1])
        }
    }

    /// Neither the type nor the relationship makes a binary part be passed over: its bytes have to agree.
    @Test(arguments: [
        ("media/image1.png", "image", "image/png"), ("customProperty1.bin", "customProperty", "x/customProperty"),
        ("printerSettings/a.bin", "printerSettings", settingsType),
        ("printerSettings/a.xml", "printerSettings", settingsType),
        ("fonts/font1.ttf", "font", "font/ttf"), ("embeddings/a.bin", "oleObject", "x/oleObject"),
    ])
    func aBinaryPartIsSearchedWhateverItIsCalled(_ path: String, _ kind: String, _ type: String) async throws {
        let isPrinter = kind == "printerSettings"
        let devmode = String(repeating: "\0", count: 65) + "\u{4}\0\0\u{48}" + String(repeating: "\0", count: 3)
        for (head, isSearched) in [("\u{1}", true), ("BM", true), ("%PDF-1", false), (devmode, !isPrinter)] {
            let book = try await Book(
                names: name("Rate", "1"), parts: [(path, kind, head + " Rate ")],
                overrides: "<Override PartName=\"/xl/\(path)\" ContentType=\"\(type)\"/>"
            ).open()
            let use = try #require(book.use)
            if path.hasSuffix(".xml"), head != devmode {
                // called XML, and it is none
                #expect(use.obstacles == [.unreadablePart])
            } else {
                #expect((use.names?.reasons[0] == .inMacro) == isSearched, "\(head.prefix(6))")
                #expect(use.obstacles == [])
            }
        }
    }

    @Test func aPartThatCannotBeRead() async throws {
        let book = try await Book(names: name("Rate", "#REF!"), parts: [("charts/c.xml", "chart", "<a><b></a>")]).open()
        let use = try #require(book.use)
        #expect(use.obstacles == [.unreadablePart] && use.basis == nil && use.names == nil)
        #expect(use.unreadable == [PartName(rawValue: "/xl/charts/c.xml")])
    }

    /// Not a single byte mentions nothing; what is broken may have mentioned something.
    @Test(arguments: ["customXml/item1.xml", "customXml/item1.dat", "data/item1.dat"])
    func anEmptyItemOfData(path: String) async throws {
        let part = PartName(rawValue: "/" + path)
        let empty = try #require(try await Book(names: name("Rate", "#REF!"), data: [(path, "")]).open().use)
        #expect(empty.obstacles == [] && empty.unreadable == [] && empty.names?.reasons == [nil])
        for text in ["<a><b></a>", "<!DOCTYPE a [<!ENTITY b \"c\">]><a/>"] {
            let broken = try #require(try await Book(names: name("Rate", "#REF!"), data: [(path, text)]).open().use)
            #expect(broken.obstacles.contains(.unreadablePart) && broken.unreadable == [part], "\(text)")
        }
        // a part of the workbook has to be there
        let chart = try await Book(names: name("Rate", "#REF!"), parts: [("charts/c.xml", "chart", "")]).open()
        #expect(try #require(chart.use).obstacles == [.unreadablePart])
    }

    /// The workbook has no such list then, and positions would mean nothing.
    @Test func aNameOutsideItsList() async throws {
        let book = try await Book(names: name("a", "1"), inWorkbook: "<x><y>\(name("b", "1"))</y></x>").open()
        #expect(try #require(book.use).obstacles == [.unreadablePart])
    }

    @Test func viewsAndPrefixes() async throws {
        let guid = "0A1B2C3D-0000-1111-2222-333344445555"
        let spelled = guid.replacing("-", with: "_")
        let book = try await Book(
            names: name("Z_\(spelled)_.wvu.Cols", "1") + name("Z_1\(spelled.dropFirst())_.wvu.Cols", "1")
                + name("_xlnm.Print_Area", "#REF!") + name("Срез_1", "1") + name("solver_opt", "1") + name("a b", "1")
                + name("Two", "1") + name("TWO", "1") + name("Bad", "1", "localSheetId=\"x\"")
                + name("Macro", "1", "vbProcedure=\"1\""),
            inWorkbook: "<customWorkbookViews><customWorkbookView guid=\"{\(guid)}\"/></customWorkbookViews>"
        ).open()
        #expect(
            try #require(book.use?.names).reasons == [
                .customView, nil, .builtin, .slicer, .solver, .notOneWord, .duplicate, .duplicate, .unreadableScope,
                .macro,
            ])
    }

    @Test func indirect() async throws {
        let names = name("Bad", "#REF!") + name("Part", "SUM(#REF!)") + name("Any", "1")
        let cell = try #require(try await Book(names: names, sheet: "<f>INDIRECT(B1)</f>").open().use)
        #expect(cell.names?.reasons == [nil, .indirect, .indirect] && cell.warnings == [.indirect])
        // in an unused name it calls nothing, in one in use it does
        let inName = names + name("Calls", "INDIRECT(S!B1)")
        let unused = try #require(try await Book(names: inName).open().use)
        #expect(unused.names?.reasons == [nil, nil, nil, nil] && unused.warnings.isEmpty)
        let used = try #require(try await Book(names: inName, sheet: "<f>Calls</f>").open().use)
        #expect(used.names?.reasons == [nil, .indirect, .indirect, .mentioned] && used.warnings == [.indirect])
    }

    private static let hiddenCalls = [
        "1+\u{A0}INDIRECT(B1)", "INDIRECT\u{A0}(B1)", "_xlfn.InDirect&#9;&#10;(B1)", "\u{3000}INDIRECT(\u{2009}B1)",
        "Evaluate(B1)", "TEXTREF(B1,TRUE)",
    ]

    /// A name such a call uses is lost for good.
    @Test(arguments: hiddenCalls) func blanksDoNotHideACall(formula: String) async throws {
        let names = name("Bad", "#REF!") + name("Any", "1")
        let cell = try #require(try await Book(names: names, sheet: "<f>\(formula)</f>").open().use)
        #expect(cell.names?.reasons == [nil, .indirect] && cell.warnings == [.indirect])
        let inName = try #require(
            try await Book(names: names + name("Calls", formula), sheet: "<f>Calls</f>").open().use)
        // a name with `EVALUATE` is a macro
        let own: NameUse.Reason = NameBody.callsXLM(formula) ? .macro : .mentioned
        #expect(inName.names?.reasons == [nil, .indirect, own] && inName.warnings == [.indirect])
    }

    /// The relationship to `M` is of a type nobody knows: the part says what it is.
    @Test(arguments: [
        ("vnd.ms-excel.macrosheet+xml", true), ("vnd.ms-excel.intlMacrosheet+xml", true),
        ("vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml", false),
    ])
    func aMacroSheetByItsContentType(type: String, isMacro: Bool) async throws {
        let book = try await Book(
            names: name("Dead", "#REF!") + name("Run", "M!$A$1") + name("Free", "S!$A$1"),
            parts: [
                (
                    "other/sheet1.xml", "unknown",
                    "<xm:macrosheet xmlns:xm=\"http://schemas.microsoft.com/office/excel/2006/main\"/>"
                )
            ],
            overrides: "<Override PartName=\"/xl/other/sheet1.xml\" ContentType=\"application/\(type)\"/>",
            sheets: "<sheet name=\"M\" sheetId=\"2\" r:id=\"p0\"/>"
        ).open()
        #expect(try #require(book.use?.names).reasons == [nil, isMacro ? .macro : nil, nil])
    }

    /// Functions of macros count in formulas, not in loose texts.
    @Test func functionsOfMacros() async throws {
        let names = name("Bad", "#REF!") + name("Any", "1")
        for (formula, isComputed) in [("RUN(B1)", true), ("NAMES()", true), ("RUN(&quot;x&quot;)", false)] {
            let cell = try #require(try await Book(names: names, sheet: "<f>\(formula)</f>").open().use)
            #expect(cell.names?.reasons == [nil, isComputed ? .indirect : nil], "\(formula)")
        }
        let loose = try #require(try await Book(names: names, sheet: "<x a=\"Run (B1), RUN(B1)\"/>").open().use)
        #expect(loose.names?.reasons == [nil, nil])
    }

    /// Charts, tables, rules, controls, VML, pivot tables: every place of the list, read by `UseScanner`.
    @Test(arguments: hiddenCalls) func aCallInEveryPlaceOfAFormula(formula: String) async throws {
        func reasons(_ element: String, _ namespace: XMLNamespace, isUTF16: Bool) async throws -> [NameUse.Reason?] {
            let uri = try #require(XMLNamespace.known.first { $0.namespace == namespace }).uri
            let root = "<r xmlns:n=\"\(uri)\">\(element)</r>"
            let book = try await Book(
                names: name("Bad", "#REF!") + name("Any", "1"), parts: [("other/part.xml", "chart", root)],
                isUTF16: isUTF16
            ).open()
            return try #require(book.use?.names).reasons
        }
        for isUTF16 in [false, true] {
            for place in FormulaPlaces.texts {
                let namespace = try #require(place.namespace)
                let element = "<n:\(place.localName)>\(formula)</n:\(place.localName)>"
                #expect(try await reasons(element, namespace, isUTF16: isUTF16) == [nil, .indirect], "\(place)")
            }
            for place in FormulaPlaces.attributes {
                let namespace = try #require(place.element.namespace)
                let element = "<n:\(place.element.localName) \(place.name.localName)=\"\(formula)\"/>"
                #expect(try await reasons(element, namespace, isUTF16: isUTF16) == [nil, .indirect], "\(place)")
            }
        }
    }
}

@Suite struct BookBasisTests {
    /// Every number of the source is counted once: in a candidate, or in a place.
    @Test func numbersOfNames() async throws {
        let book = try await Book(
            names: name("Used", "[1]D!A1+[1]D!A2+Next") + name("Next", "[2]D!A1")
                + name("Left", "[3]D!A1&amp;\"[4]\"+Bad")
                + name("Bad", "#REF!") + name("Odd", "&#91;5]D!A1"),
            links: 5, sheet: "<f>Used</f>"
        ).open()
        let basis = try #require(book.use?.basis)
        #expect(basis.names == 5)
        #expect(
            basis.candidates == [
                NameCandidate(
                    index: 2, group: .external, names: [3], holds: [3, 4], numbers: [LinkCount(number: 3, count: 1)]),
                NameCandidate(index: 3, group: .broken, names: [], holds: [], numbers: []),
                NameCandidate(
                    index: 4, group: .external, names: [], holds: [5], numbers: [LinkCount(number: 5, count: 1)]),
            ])
        #expect(
            basis.places == [
                NumberedPart(
                    part: basis.workbook, isSheet: false,
                    counts: [LinkCount(number: 1, count: 2), LinkCount(number: 2, count: 1)])
            ])
        #expect(basis.links.map(\.isHeld) == [true, true, false, false, false])
        #expect(basis.links.map(\.isMovable) == [true, true, true, true, false])
        #expect(try #require(try book.plan().book).removedLinks == [3, 4, 5])
    }

    /// `definedName/@comment` is no formula: it holds the link and pins its number.
    @Test func aNumberInAComment() async throws {
        let book = try await Book(names: name("a", "1", "comment=\"see [2]\""), links: 2).open()
        let links = try #require(book.use?.basis).links
        #expect(links.map(\.isHeld) == [false, true] && links.map(\.isMovable) == [true, false])
    }

    /// The plan cuts one `Override` and one `Relationship` per link.
    @Test func linksThatCannotBeCut() async throws {
        let path = "/xl/externalLinks/externalLink0.xml"
        let twice = try await Book(links: 2, overrides: "<Override PartName=\"\(path)\" ContentType=\"x/link+xml\"/>")
            .open()
        #expect(try #require(twice.use?.basis).links.map(\.isHeld) == [true, false])
        let shared = try await Book(
            links: 2,
            relationships: "<Relationship Id=\"z\" Type=\"\(office)/externalLink\" Target=\"\(path)\"/>"
        ).open()
        #expect(try #require(shared.use?.basis).links.map(\.isHeld) == [true, false])
    }

    /// The plan would leave the `Override` of a `.rels` that is gone.
    @Test func aRelsPartWithItsOwnOverride() async throws {
        let rels = "<Override PartName=\"/xl/externalLinks/_rels/externalLink0.xml.rels\" ContentType=\"x/rels+xml\"/>"
        let book = try await Book(links: 2, overrides: rels).open()
        #expect(try #require(book.use?.basis).links.map(\.isHeld) == [true, false])
        #expect(try #require(try book.plan().book).removedLinks == [2])
    }

    @Test func aBrokenListOfLinks() async throws {
        let extra = "<externalReferences><externalReference r:id=\"no\"/></externalReferences>"
        #expect(try #require(try await Book(links: 1, inWorkbook: extra).open().use).obstacles == [.linkListBroken])
        // a chart that a relationship calls a link
        let chart = "<c:chartSpace xmlns:c=\"\(schemas)drawingml/2006/chart\"/>"
        let wrong = extra.replacing("\"no\"", with: "\"p0\"")
        let book = try await Book(parts: [("charts/c.xml", "externalLink", chart)], inWorkbook: wrong).open()
        #expect(try #require(book.use).obstacles == [.linkListBroken] && book.use?.basis == nil)
    }

    @Test func tooMuch() async throws {
        let names = (0...NameUse.limit).map { name("n\($0)", "1") }.joined()
        let many = try #require(try await Book(names: names).open().use)
        #expect(many.obstacles == [.tooManyNames] && many.basis == nil && many.table.count == NameUse.limit + 1)
        // one text on many sheets, each body with it
        let same = (0..<2_100).map { name("a", "a", "localSheetId=\"\($0)\"") }.joined()
        let mentions = try #require(try await Book(names: same).open().use)
        #expect(mentions.obstacles == [.tooManyMentions] && mentions.basis == nil)
    }

    @Test func tooManyLinks() async throws {
        let references = String(repeating: "<externalReference r:id=\"l0\"/>", count: Int(LinkUse.limit))
        let book = try await Book(
            links: 1, inWorkbook: "<externalReferences>\(references)</externalReferences>"
        ).open()
        #expect(try #require(book.use).obstacles == [.tooManyLinks])
    }
}
