import Foundation
import Testing

@testable import XLCore
@testable import XLPackage

// L2 of names and links (design 4.2, sections 7 and 14; ADR-0013 §7). Plans are the Planner's, from a basis counted
// here: until the modules make one, what may go is taken from `expected.json` of the fixtures.

private let main = "http://schemas.openxmlformats.org/"
private let spreadsheet = "\(main)spreadsheetml/2006/main"
private let officeRels = "\(main)officeDocument/2006/relationships"
private let workbook = PartName(rawValue: "/xl/workbook.xml")
private let sheet = PartName(rawValue: "/xl/worksheets/sheet1.xml")

// MARK: a plan

/// The numbers that are edited, in one part or in one name.
private final class NumberCounter: XMLEventHandler {
    static let vocabulary = XMLVocabulary(FormulaPlaces.names + [XMLName(nil, "name"), XMLName(nil, "localSheetId")])
    let places = FormulaPlaces.Lookup(vocabulary)
    let item = vocabulary.id(of: XMLName(.spreadsheetML, "definedName"))
    let name = vocabulary.id(of: XMLName(nil, "name"))
    let scope = vocabulary.id(of: XMLName(nil, "localSheetId"))
    var counts: [UInt32: Int] = [:]
    var names: [(name: String, counts: [UInt32: Int])] = []

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        guard let id = element.name else { return .proceed }
        for place in places.attributes(of: id) where place.access == .edited {
            if let value = element.attribute(place.name) { Self.add(value, to: &counts) }
        }
        if id == item, let name, let scope, let text = element.attribute(name) {
            names.append(((element.attribute(scope).map { "\($0)!" } ?? "") + text, [:]))
        }
        return places.isText(id) ? .collectText : .proceed
    }

    func text(_ value: String, of id: XMLNameID?, depth: Int) -> XMLDirective {
        if id == item { Self.add(value, to: &names[names.count - 1].counts) } else { Self.add(value, to: &counts) }
        return .proceed
    }

    private static func add(_ formula: String, to counts: inout [UInt32: Int]) {
        for number in BracketNumber.all(in: formula) where number.meaning == .link && number.number > 0 {
            counts[number.number, default: 0] += 1
        }
    }
}

private struct Subject {
    let url: URL
    let gate: PreflightResult
    let package: ZipPackage

    init(_ url: URL) async throws {
        self.url = url
        gate = await preflight(url, limits: ReadLimits(), log: QuietLog())
        package = try #require(gate.package as? ZipPackage)
    }

    /// - Parameter forgotten: parts whose numbers the module does not tell.
    func plan(names: Set<String>, links: Set<Int>, forgotten: Set<PartName> = []) throws -> ExecutionPlan {
        func list(_ counts: [UInt32: Int]) -> [LinkCount] {
            counts.sorted { $0.key < $1.key }.map { LinkCount(number: $0.key, count: $0.value) }
        }
        let graph = try #require(gate.context?.graph)
        var places: [NumberedPart] = []
        var candidates: [NameCandidate] = []
        var total = 0
        for part in package.index.parts where !part.isPackageMetadata && !forgotten.contains(part) {
            let name = part.asciiLowercased
            guard [".xml", ".vml", ".dat"].contains(where: name.hasSuffix), !name.contains("externallink") else {
                continue
            }
            let counter = NumberCounter()
            let reader = XMLReader(vocabulary: NumberCounter.vocabulary, limits: ReadLimits())
            do {
                _ = try reader.parse(try package.stream(part), handler: counter)
            } catch {
                // macros and controls called data
                guard name.hasSuffix(".dat") else { throw error }
            }
            var counts = counter.counts
            if part == workbook {
                total = counter.names.count
                for (index, name) in counter.names.enumerated() {
                    if names.contains(name.name) {
                        candidates.append(
                            NameCandidate(
                                index: UInt32(index), group: .ordinary, names: [], holds: [],
                                numbers: list(name.counts)))
                    } else {
                        counts.merge(name.counts, uniquingKeysWith: +)
                    }
                }
                #expect(candidates.count == names.count)
            }
            if !counts.isEmpty {
                places.append(
                    NumberedPart(part: part, isSheet: name.hasPrefix("/xl/worksheets/"), counts: list(counts)))
            }
        }
        let bookLinks: [BookLink] = try BookLinks.read(workbook, in: package, limits: ReadLimits()).enumerated().map {
            index, part in
            let part = try #require(part)
            let id = try #require(
                graph.relationships(from: workbook).first {
                    if case .part(let target) = $0.target { target == part } else { false }
                }?.id)
            return BookLink(
                part: part, relationship: id,
                hasRelationships: package.index.entry(for: part.relationshipsPart) != nil,
                isHeld: !links.contains(index + 1), isMovable: true)
        }
        let basis = BookBasis(
            workbook: workbook, names: total, candidates: candidates, links: bookLinks, places: places)
        var opportunities: [OptimizationOpportunity] = []
        func offer(_ id: String, _ part: BookChangePart) {
            opportunities.append(
                OptimizationOpportunity(
                    id: OpportunityID(rawValue: id), risk: .medium, confirmations: [.definedNameRemoval],
                    changeSet: ChangeSet([], book: BookChange(basis: basis, part: part))))
        }
        if !names.isEmpty { offer("NAME-001", .names(.ordinary)) }
        if !links.isEmpty { offer("LINK-001", .links) }
        let plan = try Planner(policy: gate.policy, opportunities: opportunities)
            .plan(selection: Set(opportunities.map(\.id)))
        #expect(plan.book?.removedNames.count == names.count)
        #expect(plan.book?.removedLinks == links.sorted().map { UInt32($0) })
        return plan
    }

    /// The report, or what L2 refused. A refused copy is not left behind, and the source is not touched.
    func write(_ plan: ExecutionPlan, hooks: Executor.Hooks = Executor.Hooks()) async throws -> L2Report {
        let before = try Data(contentsOf: url)
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appending(path: "copy.\(url.pathExtension)")
        defer { #expect((try? Data(contentsOf: url)) == before) }
        do {
            let report = try await Executor.execute(
                ExecutionRequest(
                    plan: plan, granted: Set(WriteConfirmation.allCases),
                    destination: .sibling(target, overwrite: false), source: url),
                source: gate, integrity: nil, progress: NoExecutionProgress(), hooks: hooks)
            return try #require(report.l2)
        } catch ExecutionError.semanticsChanged(let report) {
            #expect(!report.passed)
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == [])
            return report
        }
    }
}

private func temporaryFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-l2book-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

/// Changes parts of the written copy and tells L1 that all is well: only L2 stands in the way.
private func damage(_ body: @escaping (inout [PackagePart]) throws -> Void) -> Executor.Hooks {
    let content = L1Report(failures: [], partsChecked: 0, duration: Fixed1(rounding: 0))
    return Executor.Hooks(
        written: { url in
            do {
                let file = try ReadOnlyFile(url: url)
                let index = try ZipArchiveReader.read(file, limits: ReadLimits())
                let package = ZipPackage(
                    file: file, index: index, limits: ReadLimits(), budget: DecompressionBudget(limit: .max))
                var parts = try index.entries.map { entry -> PackagePart in
                    var part = PackagePart(entry.entryName, "")
                    part.data = try package.stream(try #require(entry.part)).readAll(maxBytes: 1 << 24)
                    return part
                }
                try body(&parts)
                try Data(zip(parts)).write(to: url)
            } catch {
                Issue.record("\(error)")
            }
        }, l1: { _ in content })
}

private func damage(_ name: String, _ find: String, _ put: String) -> Executor.Hooks {
    damage { parts in
        let index = try #require(parts.firstIndex { $0.name == name })
        let text = String(decoding: parts[index].data, as: UTF8.self)
        #expect(text.contains(find), "no \(find) in \(name)")
        parts[index].data = Array(text.replacing(find, with: put).utf8)
    }
}

// MARK: a book with a number in every place

private let sheetText =
    #"<worksheet xmlns="\#(spreadsheet)" xmlns:r="\#(officeRels)"><sheetData>"#
    + #"<row r="1"><c r="A1"><f>[2]Data!A1+'[3]It''s &amp; so'!B2</f><v>1</v></c><c r="B1" t="str"><f>"[2]"&amp;Live</f>"#
    + #"<v>[2]Data!A1</v></c></row><row r="2"><c r="A2" t="inlineStr"><is><t>[3]Data!A1</t></is></c></row></sheetData>"#
    + #"<conditionalFormatting sqref="A1"><cfRule type="expression" dxfId="0" priority="1"><formula>[2]Data!A1&gt;1</formula>"#
    + #"</cfRule></conditionalFormatting><dataValidations count="1"><dataValidation type="list" sqref="B1">"#
    + #"<formula1>[3]Data!$A$1:$A$3</formula1></dataValidation></dataValidations><drawing r:id="d1"/>"#
    + #"<legacyDrawing r:id="d2"/><extLst><ext uri="{78C0D931-6437-407d-A8EE-F0AAD7539E65}" "#
    + #"xmlns:x14="http://schemas.microsoft.com/office/spreadsheetml/2009/9/main"><x14:conditionalFormattings>"#
    + #"<x14:conditionalFormatting xmlns:xm="http://schemas.microsoft.com/office/excel/2006/main">"#
    + #"<x14:cfRule type="expression" priority="2" id="{11111111-1111-1111-1111-111111111111}"><xm:f>[2]Data!A1</xm:f>"#
    + #"</x14:cfRule><xm:sqref>A1</xm:sqref></x14:conditionalFormatting></x14:conditionalFormattings></ext></extLst>"#
    + "</worksheet>"

private func override(_ part: String, _ type: String) -> String {
    #"<Override PartName="/xl/\#(part)" ContentType="application/vnd.openxmlformats-officedocument.\#(type)+xml"/>"#
}

private func rels(_ items: [(id: String, type: String, target: String)]) -> String {
    #"<Relationships xmlns="\#(main)package/2006/relationships">"#
        + items.map {
            #"<Relationship Id="\#($0.id)" Type="\#(officeRels)/\#($0.type)" Target="\#($0.target)""#
                + ($0.type == "externalLinkPath" ? #" TargetMode="External"/>"# : "/>")
        }.joined() + "</Relationships>"
}

/// Links 1 to 4; the first is free, the second and the third have one address and other saved data. Names: `Dead`
/// and `Live`, of which the sheet uses the second.
private let spreadsheetType = "application/vnd.openxmlformats-officedocument.spreadsheetml."

private func parts() -> [PackagePart] {
    var parts = smallWorkbook(
        workbook: #"<?xml version="1.0"?><workbook xmlns="\#(spreadsheet)" xmlns:r="\#(officeRels)"><sheets>"#
            + #"<sheet name="S" sheetId="1" r:id="r1"/></sheets><externalReferences>"#
            + (1...4).map { #"<externalReference r:id="L\#($0)"/>"# }.joined()
            + #"</externalReferences><definedNames><definedName name="Dead">[1]Data!$A$1</definedName>"#
            + #"<definedName name="Live">[3]Data!$A$1+[4]Data!$A$1</definedName></definedNames>"#
            + "</workbook>", sheet: sheetText)
    parts[0].data = Array(
        String(decoding: parts[0].data, as: UTF8.self).replacing(
            "</Types>",
            with: override("worksheets/sheet1.xml", "spreadsheetml.worksheet")
                + override("charts/chart1.xml", "drawingml.chart") + override("drawings/drawing1.xml", "drawing")
                + (1...4).map { override("externalLinks/externalLink\($0).xml", "spreadsheetml.externalLink") }.joined()
                + #"<Default Extension="vml" ContentType="application/vnd.openxmlformats-officedocument.vmlDrawing"/>"#
                + "</Types>"
        ).utf8)
    parts[3] = PackagePart(
        "xl/_rels/workbook.xml.rels",
        rels(
            [("r1", "worksheet", "worksheets/sheet1.xml")]
                + (1...4).map { ("L\($0)", "externalLink", "externalLinks/externalLink\($0).xml") }))
    parts += [
        PackagePart(
            "xl/worksheets/_rels/sheet1.xml.rels",
            rels([("d1", "drawing", "../drawings/drawing1.xml"), ("d2", "vmlDrawing", "../drawings/vmlDrawing1.vml")])),
        PackagePart("xl/drawings/_rels/drawing1.xml.rels", rels([("c1", "chart", "../charts/chart1.xml")])),
        PackagePart(
            "xl/drawings/drawing1.xml",
            #"<xdr:wsDr xmlns:xdr="\#(main)drawingml/2006/spreadsheetDrawing"><xdr:sp macro="[2]!Run" "#
                + #"textlink="'[3]Data'!$A$1"/></xdr:wsDr>"#),
        PackagePart(
            "xl/drawings/vmlDrawing1.vml",
            #"<xml xmlns:v="urn:schemas-microsoft-com:vml" xmlns:x="urn:schemas-microsoft-com:office:excel">"#
                + #"<v:shape fillcolor="window [3]"><x:ClientData ObjectType="Drop"><x:FmlaRange>[4]Data!$A$1:$A$2"#
                + "</x:FmlaRange></x:ClientData></v:shape></xml>"),
        PackagePart(
            "xl/charts/chart1.xml",
            #"<c:chartSpace xmlns:c="\#(main)drawingml/2006/chart"><c:ser><c:f>[2]Data!$A$1</c:f><c:f>[3]Data!$A$1</c:f>"#
                + "</c:ser></c:chartSpace>"),
    ]
    for number in 1...4 {
        parts.append(
            PackagePart(
                "xl/externalLinks/externalLink\(number).xml",
                #"<externalLink xmlns="\#(spreadsheet)" xmlns:r="\#(officeRels)"><externalBook r:id="x1"/></externalLink>"#
            ))
        parts.append(
            PackagePart(
                "xl/externalLinks/_rels/externalLink\(number).xml.rels",
                rels([("x1", "externalLinkPath", number == 2 ? "Book3.xlsx" : "Book\(number).xlsx")])))
    }
    return parts
}

private func withBook<Result>(
    _ parts: [PackagePart] = parts(), _ body: (Subject) async throws -> Result
) async throws -> Result {
    let folder = try temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appending(path: "source.xlsx")
    try Data(zip(parts)).write(to: url)
    return try await body(try await Subject(url))
}

private struct Expected: Decodable {
    let removedNames: [String]
    let removedLinks: [Int]
    let mustCatch: [String]?
}

private func expected(_ card: String) throws -> [String: Expected] {
    try JSONDecoder().decode(
        [String: Expected].self, from: try Data(contentsOf: Fixtures.url("\(card)/expected.json")))
}

@Suite struct L2BookTests {
    // MARK: right copies

    static let fixtures: [String] = ["LINK-001", "NAME-001"].flatMap { card in
        ((try? expected(card)) ?? [:]).filter { !$0.value.removedNames.isEmpty || !$0.value.removedLinks.isEmpty }
            .map { "\(card)/\($0.key)" }.sorted()
    }

    @Test func thereAreFixtures() {
        #expect(Self.fixtures.count == 73)
    }

    @Test(arguments: fixtures)
    func aRightCopyOfAFixturePasses(_ name: String) async throws {
        let entry = try #require(
            try expected(String(name.prefix(8)))[String(name.dropFirst(9))])
        let subject = try await Subject(Fixtures.url(name))
        let report = try await subject.write(
            try subject.plan(names: Set(entry.removedNames), links: Set(entry.removedLinks)))
        #expect(report.differences == [])
        #expect(report.partsChecked >= 2)
    }

    @Test func everyPlaceOfANumberPasses() async throws {
        try await withBook { book in
            let plan = try book.plan(names: ["Dead"], links: [1])
            // workbook, chart, drawing, VML; the report counts the sheet and three links too
            #expect(plan.changes.filter { if case .editFormulas = $0.action { true } else { false } }.count == 4)
            let report = try await book.write(plan)
            #expect(report == L2Report(sheetsChecked: 1, partsChecked: 8, differences: []))
            #expect(try await book.write(plan, hooks: damage { _ in }).passed)
            // names alone, and a report of before 0.4
            #expect(try await book.write(try book.plan(names: ["Dead"], links: [])).sheetsChecked == 0)
            let old = Data(#"{"sheetsChecked":2,"differences":[],"differenceCount":0}"#.utf8)
            #expect(
                try JSONDecoder().decode(L2Report.self, from: old) == L2Report(sheetsChecked: 2, differences: []))
            #expect(try JSONDecoder().decode(L2Report.self, from: JSONEncoder().encode(report)) == report)
        }
    }

    // MARK: names that are still used

    static let used: [(fixture: String, name: String, part: String)] = [
        ("neg_indirect_constant.xlsx", "Rate", ""), ("neg_indirect_constant.xlsx", "Total", ""),
        ("neg_indirect_constant.xlsx", "Tail", ""), ("neg_power_query.xlsx", "InQuery", "/customXml/item1.xml"),
        ("neg_vba_names.xlsm", "Rate", "/xl/vbaProject.bin"), ("neg_vba_names.xlsm", "Ставка", "/xl/vbaProject.bin"),
        ("neg_vba_names.xlsm", "InForm", "/xl/vbaProject.bin"), ("neg_vba_names.xlsm", "Форма", "/xl/vbaProject.bin"),
        ("neg_every_place.xlsx", "InCell", sheet.rawValue), ("neg_every_place.xlsx", "InCF", sheet.rawValue),
        ("neg_every_place.xlsx", "InDV", sheet.rawValue), ("neg_every_place.xlsx", "InX14", sheet.rawValue),
        ("neg_every_place.xlsx", "InLink", sheet.rawValue),
        ("neg_every_place.xlsx", "InMacro", "/xl/drawings/drawing1.xml"),
        ("neg_every_place.xlsx", "InText", "/xl/drawings/drawing1.xml"),
        ("neg_every_place.xlsx", "InChart", "/xl/charts/chart1.xml"),
        ("neg_every_place.xlsx", "InVml", "/xl/drawings/vmlDrawing1.vml"),
        ("neg_every_place.xlsx", "InPivot", "/xl/pivotCache/pivotCacheDefinition1.xml"),
        ("pos_utf16_sheet.xlsx", "InWide", ""), ("neg_case.xlsx", "моёимя", ""), ("neg_case.xlsx", "USED", ""),
        ("pos_chain.xlsx", "Middle", ""), ("pos_unused.xlsx", "Used", sheet.rawValue),
        ("neg_vba_names.xlsm", "InComment", "/xl/vbaProject.bin"),
        ("neg_power_query_elsewhere.xlsx", "InQuery", "/xl/queries/item1.xml"),
        ("neg_query_table.xlsx", "0!My_data", "/xl/queryTables/queryTable1.xml"),
        ("neg_power_query_list.xlsx", "Plain", "/customXml/item1.xml"),
        ("neg_power_query_data.xlsx", "InQuery", "/customXml/item1.dat"),
        ("neg_query_table_data.xlsx", "0!My_data", "/customXml/item1.dat"),
        ("neg_vba_names_data.xlsm", "Rate", "/customXml/macros.dat"),
        ("neg_activex_data.xlsx", "InControl", "/xl/data/one.dat"),
        ("neg_activex_data.xlsx", "InOther", "/xl/data/two.dat"),
        ("neg_new_part_data.xlsx", "InView", "/customXml/view.xml"),
        ("pos_user_data.xlsx", "InWrapped", "/customXml/item1.xml"),
        ("neg_printer_by_type.xlsx", "InChart", "/xl/charts/chart1.bin"),
        ("neg_printer_by_relationship.xlsx", "InChart", "/xl/printerSettings/printerSettings1.bin"),
    ]

    /// The module missed a use; the plan and the copy agree, and L1 has nothing against it.
    @Test(arguments: used)
    func aRemovedNameInUseIsRefused(_ fixture: String, name: String, part: String) async throws {
        let subject = try await Subject(Fixtures.url("NAME-001/\(fixture)"))
        let report = try await subject.write(try subject.plan(names: [name], links: []))
        #expect(!report.passed)
        #expect(report.differences.allSatisfy { $0.check == .definedNames })
        if !part.isEmpty { #expect(report.differences.map(\.part.rawValue) == [part]) }
    }

    /// A text of a cell becomes a name: which one no search can tell. The part is the one with the call, or that
    /// mentions a name with one; a macro among the names is in use by itself.
    @Test(arguments: [
        ("neg_evaluate.xlsm", ["/xl/workbook.xml", "/xl/worksheets/sheet1.xml"]),
        ("neg_macro_sheet_run.xlsm", ["/xl/macrosheets/sheet1.xml"]),
        ("neg_indirect_in_name.xlsx", ["/xl/worksheets/sheet1.xml"]),
    ])
    func aComputedCallHoldsEveryNameButErrors(_ fixture: String, parts: [String]) async throws {
        let subject = try await Subject(Fixtures.url("NAME-001/\(fixture)"))
        for name in ["Rate", "Far", "Plain"] {
            let plan = try subject.plan(names: [name], links: [])
            let report = try await subject.write(plan)
            #expect(report.differences.map(\.part.rawValue) == parts, "\(name)")
            #expect(report.differences.allSatisfy { $0.check == .definedNames })
            let result = try await comparison(subject, plan).result
            #expect(result.outcome == .incomplete && result.unreadable.map(\.part.rawValue) == parts, "\(name)")
        }
        let plan = try subject.plan(names: ["Bad"], links: [])
        #expect(try await subject.write(plan).passed)
        #expect(try await comparison(subject, plan).result.outcome == .same)
    }

    /// The names are taken by a feature, or no search would find them, whatever the plan says of them.
    @Test(arguments: [
        ("neg_reserved.xlsx", "0!solver_adj"), ("neg_reserved.xlsx", "Slicer_Region"),
        ("neg_custom_view.xlsx", "0!Z_11111111_2222_3333_4444_555555555555_.wvu.PrintArea"),
        ("neg_not_one_word.xlsx", "Two words"), ("neg_not_one_word.xlsx", "A+B"), ("neg_evaluate.xlsm", "Calc"),
        ("neg_macro_name.xlsm", "Fn"),
    ])
    func aNameOfAFeatureMayNotGo(_ fixture: String, name: String) async throws {
        let subject = try await Subject(Fixtures.url("NAME-001/\(fixture)"))
        let plan = try subject.plan(names: [name], links: [])
        let report = try await subject.write(plan)
        #expect(report.differences.contains(L2Difference(part: workbook, check: .definedNames)))
        let result = try await comparison(subject, plan).result
        #expect(result.outcome == .different)
        #expect(result.nameDifferences.contains { $0.kind == .reserved && name.hasSuffix($0.name.value) }, "\(result)")
    }

    /// Of names: whether the one with the call is in use decides.
    @Test func aCallInANameNobodyMentionsHoldsNothing() async throws {
        let calls = "<definedName name=\"Calls\">INDIRECT(S!$A$1)</definedName></definedNames>"
        for (formula, isRefused) in [("1", false), ("Calls", true), ("\"calls\"", true), ("Call", false)] {
            let parts = try changed(try book(formula: formula), "xl/workbook.xml", "</definedNames>", calls)
            try await withBook(parts) { book in
                let report = try await book.write(try book.plan(names: ["Dead"], links: []))
                #expect(report.differences == (isRefused ? [L2Difference(part: sheet, check: .definedNames)] : []))
            }
        }
        // Excel takes it by itself
        let parts = try changed(
            try book(formula: "1"), "xl/workbook.xml", "</definedNames>",
            calls.replacing("Calls", with: "_xlnm.Criteria"))
        try await withBook(parts) { book in
            let report = try await book.write(try book.plan(names: ["Dead"], links: []))
            #expect(report.differences == [L2Difference(part: workbook, check: .definedNames)])
        }
    }

    // MARK: numbers

    @Test func aPartTheModuleForgotIsRefused() async throws {
        try await withBook { book in
            for name in [
                "charts/chart1.xml", "drawings/drawing1.xml", "drawings/vmlDrawing1.vml", "worksheets/sheet1.xml",
            ] {
                let part = PartName(rawValue: "/xl/\(name)")
                let report = try await book.write(try book.plan(names: ["Dead"], links: [1], forgotten: [part]))
                #expect(report.differences == [L2Difference(part: part, check: .linkTargets)], "\(name)")
            }
        }
    }

    struct Damage: Sendable, CustomTestStringConvertible {
        let part: String
        let find: String
        let put: String
        let check: L2Check
        var testDescription: String { "\(part): \(put)" }
    }

    /// In the right copy 2, 3, 4 have become 1, 2, 3; the new 1 and 2 have the same address.
    static let damages: [Damage] = {
        func at(_ part: String, _ check: L2Check, _ changes: [(String, String)]) -> [Damage] {
            changes.map { Damage(part: "xl/\(part)", find: $0.0, put: $0.1, check: check) }
        }
        return at(
            "worksheets/sheet1.xml", .content,
            [
                ("<f>[1]Data!A1", "<f>[2]Data!A1"), ("<f>[1]Data!A1", "<f>[3]Data!A1"),
                ("<f>[1]Data!A1", "<f>[4]Data!A1"), ("'[2]It", "'[1]It"), (#""[2]""#, #""[1]""#),
                ("<v>[2]Data!A1", "<v>[1]Data!A1"), ("<t>[3]Data!A1", "<t>[2]Data!A1"),
            ])
            + at("worksheets/sheet1.xml", .formatRules, [("[1]Data!A1&gt;1", "[2]Data!A1&gt;1")])
            + at(
                "worksheets/sheet1.xml", .otherElements,
                [("<formula1>[2]", "<formula1>[1]"), ("<xm:f>[1]", "<xm:f>[2]")])
            + at(
                "charts/chart1.xml", .linkTargets,
                [
                    ("[1]Data!$A$1</c:f><c:f>[2]", "[2]Data!$A$1</c:f><c:f>[1]"), ("[1]Data", "[4]Data"),
                    ("$A$1", "$A$2"),
                ])
            + at(
                "drawings/drawing1.xml", .linkTargets,
                [(#"macro="[1]"#, #"macro="[2]"#), ("'[2]Data'", "'[3]Data'")])
            + at(
                "drawings/vmlDrawing1.vml", .linkTargets,
                [("window [3]", "window [2]"), (">[3]Data", ">[4]Data")])
            + at(
                "workbook.xml", .definedNames,
                [
                    ("[2]Data!$A$1+", "[1]Data!$A$1+"), ("[2]Data!$A$1+[3]", "[3]Data!$A$1+[2]"), ("$A$1<", "$A$2<"),
                    (#"name="Live""#, #"name="Dead""#),
                    ("</definedNames>", "<definedName name=\"New\">1</definedName></definedNames>"),
                    ("<definedNames>", "<definedNames><!-- -->"),
                ])
            + at(
                "workbook.xml", .externalLinks,
                [
                    (#"<externalReference r:id="L4"/>"#, ""),
                    (#""L2"/><externalReference r:id="L3""#, #""L3"/><externalReference r:id="L2""#),
                ])
            + at("workbook.xml", .otherElements, [(#"sheetId="1""#, #"sheetId="2""#)])
            + at("_rels/workbook.xml.rels", .externalLinks, [("externalLink3.xml", "externalLink4.xml")])
            + at("workbook.xml", .unreadable, [("</workbook>", "")])
            + at("charts/chart1.xml", .unreadable, [("</c:chartSpace>", "")])
    }()

    @Test(arguments: damages)
    func aDamagedCopyIsRefused(_ change: Damage) async throws {
        try await withBook { book in
            let report = try await book.write(
                try book.plan(names: ["Dead"], links: [1]), hooks: damage(change.part, change.find, change.put))
            #expect(report.differences.contains { $0.check == change.check }, "\(report.differences)")
        }
    }

    @Test func aRowIsNamed() async throws {
        try await withBook { book in
            let report = try await book.write(
                try book.plan(names: ["Dead"], links: [1]),
                hooks: damage("xl/worksheets/sheet1.xml", "<f>[1]Data!A1", "<f>[2]Data!A1"))
            #expect(report.differences.contains(L2Difference(part: sheet, check: .content, row: 1)))
        }
    }

    /// The whole sheet or chart as it was: nobody changed the numbers.
    @Test func numbersLeftAsTheyWereAreRefused() async throws {
        let source = parts()
        try await withBook(source) { book in
            let plan = try book.plan(names: ["Dead"], links: [1])
            for part in source where part.name.hasPrefix("xl/charts/c") || part.name.hasPrefix("xl/worksheets/s") {
                let report = try await book.write(
                    plan,
                    hooks: damage { parts in
                        let index = try #require(parts.firstIndex { $0.name == part.name })
                        parts[index].data = part.data
                    })
                #expect(!report.passed, "\(part.name)")
            }
        }
    }

    /// Names and new numbers leave the styles of the cells alone, whether or not anybody can read them.
    @Test(arguments: ["UTF-16", "twice", "another root"]) func stylesThatCannotBeRead(how: String) async throws {
        var parts = try changed(parts(), "xl/worksheets/sheet1.xml", #"<c r="A1">"#, #"<c r="A1" s="1">"#)
        let relationship = #"<Relationship Id="ID" Type="\#(officeRels)/styles" Target="styles.xml"/>"#
        for id in how == "twice" ? ["y1", "y2"] : ["y1"] {
            parts = try changed(
                parts, "xl/_rels/workbook.xml.rels", "</Relationships>",
                relationship.replacing("ID", with: id) + "</Relationships>")
        }
        parts = try changed(
            parts, "[Content_Types].xml", "</Types>", override("styles.xml", "spreadsheetml.styles") + "</Types>")
        let text = #"<styleSheet xmlns="\#(spreadsheet)"><cellXfs count="2"><xf/><xf/></cellXfs></styleSheet>"#
        let wide: [UInt8] = [0xFF, 0xFE] + text.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
        let bytes: [UInt8] =
            how == "UTF-16"
            ? wide : Array(text.replacing("styleSheet", with: how == "another root" ? "sst" : "styleSheet").utf8)
        var styles = PackagePart("xl/styles.xml", "")
        styles.data = bytes
        parts.append(styles)
        try await withBook(parts) { book in
            let plan = try book.plan(names: ["Dead"], links: [1])
            #expect(plan.changes.contains { if case .editSheet = $0.action { true } else { false } })
            #expect(try await book.write(plan).differences == [])
            // a cell of another style is still seen
            let other = damage("xl/worksheets/sheet1.xml", #"<c r="A1" s="1">"#, #"<c r="A1" s="2">"#)
            #expect(try await book.write(plan, hooks: other).passed == false)
        }
    }

    /// The plan says other names and links than the parts lost.
    @Test func thePlanMustSayWhatGoes() async throws {
        try await withBook { book in
            let plan = try book.plan(names: ["Dead"], links: [1])
            func report(_ outcome: BookOutcome) async throws -> [L2Check] {
                try await book.write(
                    ExecutionPlan(
                        selected: plan.selected, changes: plan.changes, scope: plan.scope,
                        requiredConfirmations: plan.requiredConfirmations, book: outcome)
                ).differences.map(\.check)
            }
            #expect(try await report(BookOutcome(removedNames: [1], removedLinks: [1])).contains(.definedNames))
            #expect(try await report(BookOutcome(removedLinks: [1])).contains(.definedNames))
            #expect(try await report(BookOutcome(removedNames: [0, 7], removedLinks: [1])).contains(.definedNames))
            #expect(try await report(BookOutcome(removedNames: [0], removedLinks: [2])) == [.externalLinks])
            #expect(try await report(BookOutcome(removedNames: [0])) == [.externalLinks])
            #expect(try await report(BookOutcome(removedNames: [0], removedLinks: [1, 9])) == [.externalLinks])
        }
    }

    /// `Dead` is called by nothing but the address of a hyperlink.
    @Test(arguments: [
        ("#Dead", true), ("#S!Dead", true), ("#'S'!Dead", true), ("#%44ea%64", true), ("#Dea%", false),
        ("#Live", false), ("Dead", false), ("Book.xlsx#Dead", false),
    ])
    func aHyperlinkToARemovedNameIsRefused(_ target: String, isRefused: Bool) async throws {
        var parts = parts()
        let index = try #require(parts.firstIndex { $0.name == "xl/drawings/_rels/drawing1.xml.rels" })
        parts[index].data = Array(
            String(decoding: parts[index].data, as: UTF8.self).replacing(
                "</Relationships>",
                with: #"<Relationship Id="h" Type="\#(officeRels)/hyperlink" Target="\#(target)" "#
                    + #"TargetMode="External"/>"#
                    + "</Relationships>"
            ).utf8)
        try await withBook(parts) { book in
            let report = try await book.write(try book.plan(names: ["Dead"], links: [1]))
            let part = PartName(rawValue: "/xl/drawings/_rels/drawing1.xml.rels")
            #expect(report.differences == (isRefused ? [L2Difference(part: part, check: .definedNames)] : []))
        }
    }

    /// Places whose number is never edited: it must lead where it led.
    @Test func aMovedNumberInAHeldPlaceIsRefused() async throws {
        let chart2012 = "http://schemas.microsoft.com/office/drawing/2012/chart"
        for text in [
            #"<c:x xmlns:c="\#(main)drawingml/2006/chart" xmlns:e="\#(chart2012)"><e:sqref>[2]Data!A1</e:sqref></c:x>"#,
            #"<c:x xmlns:c="\#(main)drawingml/2006/chart" xmlns:d="urn:d"><d:sp macro="[2]!Run"/></c:x>"#,
            #"<x xmlns="\#(spreadsheet)"><objectPr macro="[2]!Run"/></x>"#,
            #"<x xmlns="\#(spreadsheet)"><oleObject link="[2]!Run"/></x>"#,
        ] {
            let part = PackagePart("xl/charts/other.xml", text)
            try await withBook(parts() + [part]) { book in
                let report = try await book.write(
                    try book.plan(names: ["Dead"], links: [1], forgotten: [PartName(rawValue: "/xl/charts/other.xml")]))
                #expect(report.differences.map(\.check) == [.linkTargets], "\(text)")
            }
        }
    }

    // MARK: the review of 0.4 (T24a)

    private func changed(_ parts: [PackagePart], _ name: String, _ find: String, _ put: String) throws -> [PackagePart]
    {
        var parts = parts
        let index = try #require(parts.firstIndex { $0.name == name })
        let text = String(decoding: parts[index].data, as: UTF8.self)
        #expect(text.contains(find))
        parts[index].data = Array(text.replacing(find, with: put).utf8)
        return parts
    }

    /// The group the plan gives (here always `ordinary`) says nothing: L2 reads the bodies.
    @Test(arguments: [
        ("Plain", false), ("Hidden", false), ("Empty", false), ("Quoted", false), ("Broken", true),
        ("Partly", true), ("Dead", true),
    ])
    func macrosNobodyCanReadHoldAllButDeadNames(_ name: String, goes: Bool) async throws {
        var parts = try changed(
            parts(), "xl/workbook.xml", "</definedNames>",
            #"<definedName name="Plain">S!$A$1</definedName><definedName name="Hidden" hidden="1">1</definedName>"#
                + #"<definedName name="Empty"/>"#
                + #"<definedName name="Quoted">"[1]Data!A1"</definedName><definedName name="Broken">#REF!</definedName>"#
                + #"<definedName name="Partly">S!$A$1+S!#REF!</definedName></definedNames>"#)
        parts = try changed(
            parts, "[Content_Types].xml", "</Types>",
            #"<Default Extension="bin" ContentType="application/vnd.ms-office.vbaProject"/></Types>"#)
        parts.append(PackagePart("xl/vbaProject.bin", "no project"))
        try await withBook(parts) { book in
            let report = try await book.write(try book.plan(names: [name], links: []))
            let part = PartName(rawValue: "/xl/vbaProject.bin")
            #expect(report.differences == (goes ? [] : [L2Difference(part: part, check: .unreadable)]))
        }
    }

    /// Whatever the module lists as broken or of another book is dead for L2 too, or right copies would be refused.
    @Test func whatIsDeadForTheModuleIsDeadForL2() {
        // nothing left open: Excel writes no such formula
        let pieces = [
            "[1]!", "[1]S!", "[0]!", "[12]S:T!", "S!", "'S 1'!", "'[2]S'!", "'[3]It''s'!", "\"[1]S!\"", "\"'\"",
            "#REF!",
            "#N/A", "Name", "$A$1", "+", "(", ")", " ", ",", "T[1]", "T[[a]:[b]]", "\u{A0}", "\u{2009}", ":", "Итог",
        ]
        var generator = SystemRandomNumberGenerator()
        var dead = 0
        for _ in 0..<40_000 {
            let body = (0..<Int.random(in: 1...6, using: &generator)).map { _ in
                pieces.randomElement(using: &generator) ?? ""
            }.joined()
            guard [.broken, .external].contains(NameBody.listing(NameBody.kind(of: body), isHidden: false)) else {
                continue
            }
            dead += 1
            #expect(BookNameTexts.isDead(body), "\(body)")
        }
        #expect(dead > 1_000)
        for body in ["", "1", "S!$A$1", "[0]!Name", #""[1]Data!A1""#, "T[1]", "#N/A"] {
            #expect(!BookNameTexts.isDead(body), "\(body)")
        }
    }

    /// Nothing mentions them, and still they may not go.
    @Test(arguments: [
        (#"name="Auto_Open_Report""#, "S!$A$1", true), (#"name="auto_close""#, "#REF!", true),
        (#"name="Print_Area""#, "S!$A$1", true), (#"name="_xlnm.Extract""#, "S!$A$1", true),
        (#"name="Key" shortcutKey="k""#, "S!$A$1", true), (#"name="Group" functionGroupId="1""#, "1", true),
        (#"name="Flag" xlm="1""#, "S!$A$1", true), (#"name="Sheet""#, "Macro1!$A$1", true),
        (#"name="Quoted""#, "'macro1'!$A$1", true), (#"name="Print_Areas""#, "S!$A$1", false),
        (#"name="MyAuto_Open""#, "S!$A$1", false), (#"name="Flag0" xlm="0""#, "S!$A$1", false),
        (#"name="Text""#, "&quot;Macro1!&quot;", false),
    ])
    func aNameExcelTakesByItselfMayNotGo(_ attributes: String, body: String, isRefused: Bool) async throws {
        let parts = try macroBook("<definedName \(attributes)>\(body)</definedName>")
        let name = try #require(attributes.split(separator: "\"").dropFirst().first.map(String.init))
        try await withBook(parts) { book in
            let plan = try book.plan(names: [name], links: [])
            let report = try await book.write(plan)
            #expect(report.differences == (isRefused ? [L2Difference(part: workbook, check: .definedNames)] : []))
            let result = try await comparison(book, plan).result
            #expect(result.outcome == (isRefused ? .different : .same))
            #expect(result.nameDifferences.map(\.kind) == (isRefused ? [.reserved] : []))
        }
    }

    /// The type of the relationship to the sheet of macros is one nobody knows: the part says what it is.
    @Test(arguments: [
        ("vnd.ms-excel.macrosheet+xml", true), ("vnd.ms-excel.intlMacrosheet+xml", true), ("xml", false),
    ])
    func aMacroSheetByItsContentType(type: String, isRefused: Bool) async throws {
        let parts = try macroBook(
            #"<definedName name="Run">Macro1!$A$1</definedName>"#, relationship: "urn:unknown", type: type)
        try await withBook(parts) { book in
            let plan = try book.plan(names: ["Run"], links: [])
            let report = try await book.write(plan)
            #expect(report.differences == (isRefused ? [L2Difference(part: workbook, check: .definedNames)] : []))
            let result = try await comparison(book, plan).result
            #expect(result.nameDifferences.map(\.kind) == (isRefused ? [.reserved] : []))
        }
    }

    /// The names of `parts()` and `name`, and the sheet `Macro1`.
    private func macroBook(
        _ name: String,
        relationship: String = "http://schemas.microsoft.com/office/2006/relationships/xlMacrosheet",
        type: String = "vnd.ms-excel.macrosheet+xml"
    ) throws -> [PackagePart] {
        var parts = try changed(
            parts(), "xl/workbook.xml", "</definedNames>",
            name + "</definedNames>")
        parts = try changed(
            parts, "xl/workbook.xml", "</sheets>", #"<sheet name="Macro1" sheetId="9" r:id="m1"/></sheets>"#)
        parts = try changed(
            parts, "xl/_rels/workbook.xml.rels", "</Relationships>",
            #"<Relationship Id="m1" Type="\#(relationship)" "#
                + #"Target="macrosheets/sheet1.xml"/></Relationships>"#)
        parts = try changed(
            parts, "[Content_Types].xml", "</Types>",
            #"<Override PartName="/xl/macrosheets/sheet1.xml" ContentType="application/\#(type)"/>"#
                + "</Types>")
        parts.append(
            PackagePart(
                "xl/macrosheets/sheet1.xml",
                #"<xm:macrosheet xmlns:xm="http://schemas.microsoft.com/office/excel/2006/main"/>"#))
        return parts
    }

    /// `f`: the formula of a cell, or of a threshold; `text`: of another cell.
    private func book(formula: String, inRule: Bool = false, text: String = "x", isShared: Bool = false) throws
        -> [PackagePart]
    {
        let formula = formula.replacing("&", with: "&amp;").replacing("\"", with: "&quot;")
        var parts = try changed(
            parts(), "xl/worksheets/sheet1.xml", "</sheetData>",
            #"<row r="9"><c r="A9"><f>\#(inRule ? "1" : formula)</f></c>"#
                + (isShared
                    ? ""
                    : #"<c r="B9" t="inlineStr"><is><r><t>\#(text.prefix(1))</t></r><r><t>"#
                        + #"\#(text.dropFirst())</t></r><rPh sb="0" eb="1"><t>zz</t></rPh></is></c>"#)
                + "</row></sheetData>")
        if inRule {
            parts = try changed(
                parts, "xl/worksheets/sheet1.xml", "<dataValidations",
                #"<conditionalFormatting sqref="A2"><cfRule type="colorScale" priority="7"><colorScale>"#
                    + #"<cfvo type="formula" val="\#(formula)"/><cfvo type="max"/><color rgb="FF000000"/>"#
                    + #"<color rgb="FFFFFFFF"/></colorScale></cfRule></conditionalFormatting><dataValidations"#)
        }
        if isShared {
            parts.append(
                PackagePart("xl/sharedStrings.xml", #"<sst xmlns="\#(spreadsheet)"><si><t>\#(text)</t></si></sst>"#))
            parts = try changed(
                parts, "[Content_Types].xml", "</Types>",
                override("sharedStrings.xml", "spreadsheetml.sharedStrings") + "</Types>")
        }
        return parts
    }

    /// `Dead` refers to another book, which is more than an error: an unknown address may be its name.
    @Test(
        arguments: [
            ("INDIRECT(A1)", true), ("indirect (\"De\"&A1)", true), ("INDIRECT(\"A1\",A2)", false),
            ("INDIRECT( \"A1\" )", false), ("INDIRECT(\"Dead\")", true), ("MYINDIRECT(A1)", false), ("INDIRECT", false),
            ("MAP(A1:A2,_xleta.INDIRECT)", true), ("EVALUATE(A1)", true), ("_xlfn.EVALUATE(A1)", true),
            ("EVALUATE(\"1+1\")", false), ("TEXTREF(A1)", true), ("TEXTREF(\"A1\",TRUE)", false),
        ])
    func anIndirectOfAComputedAddressHoldsTheNames(_ formula: String, isRefused: Bool) async throws {
        for inRule in [false, true] {
            try await withBook(try book(formula: formula, inRule: inRule)) { book in
                let report = try await book.write(try book.plan(names: ["Dead"], links: []))
                #expect(report.differences == (isRefused ? [L2Difference(part: sheet, check: .definedNames)] : []))
            }
        }
    }

    /// Functions of macros stand in formulas only: in a loose text `Run (` is a word.
    @Test(arguments: [
        ("RUN(A1)", true), ("RUN(\"Mac\")", false), ("RUN(\"Mac\",A1)", true), ("RUN (A1)", false),
        ("MYRUN(A1)", false),
        ("DEFINE.NAME(\"New\",A1)", true), ("GET.NAME(A1)", true), ("NAMES()", true), ("GET.CELL(7,A1)", false),
        ("GOTO(A1)", true), ("RUN", false),
    ])
    func aFunctionOfMacrosHoldsTheNames(_ formula: String, isRefused: Bool) async throws {
        for inRule in [false, true] {
            try await withBook(try book(formula: formula, inRule: inRule)) { book in
                let report = try await book.write(try book.plan(names: ["Dead"], links: []))
                let isRefused = isRefused && !inRule
                #expect(report.differences == (isRefused ? [L2Difference(part: sheet, check: .definedNames)] : []))
            }
        }
    }

    @Test func anIndirectDoesNotHoldAnError() async throws {
        let parts = try changed(try book(formula: "INDIRECT(A1)"), "xl/workbook.xml", "[1]Data!$A$1", "'S'!#REF!")
        try await withBook(parts) { book in
            let report = try await book.write(try book.plan(names: ["Dead"], links: []))
            #expect(report.passed)
        }
        for body in ["#REF!", " S!#REF! ", "'It''s'!#REF!"] { #expect(RemovedNameKinds.isOnlyError(body), "\(body)") }
        for body in ["", "S!$A$1+#REF!", "#REF!+1", "[1]S!#REF!", "'[1]S'!#REF!", "'A'!B1+'C'!#REF!"] {
            #expect(!RemovedNameKinds.isOnlyError(body), "\(body)")
        }
    }

    /// The address is put together from the text of a cell.
    @Test(
        arguments: [
            ("HYPERLINK(\"#\"&B9,\"x\")", "Dead", true), ("HYPERLINK(B9)", "#dead", true),
            ("HYPERLINK(B9)", "#S!Dead", true),
            ("HYPERLINK(B9)", "S!Dead", true), ("HYPERLINK(B9)", " Dead ", true), ("HYPERLINK(B9)", "Dead end", false),
            ("HYPERLINK(\"http://a\",B9)", "Dead", false), ("B9", "Dead", false),
        ])
    func aComputedAddressHoldsTheNamesInCells(_ formula: String, text: String, isRefused: Bool) async throws {
        for isShared in [false, true] {
            try await withBook(try book(formula: formula, text: text, isShared: isShared)) { book in
                let plan = try book.plan(names: ["Dead"], links: [])
                let part = isShared ? PartName(rawValue: "/xl/sharedStrings.xml") : sheet
                let report = try await book.write(plan)
                #expect(report.differences == (isRefused ? [L2Difference(part: part, check: .definedNames)] : []))
                let result = try await comparison(book, plan).result
                #expect(result.outcome == (isRefused ? .different : .same))
                #expect(result.nameDifferences.map(\.kind) == (isRefused ? [.used] : []))
            }
        }
    }

    /// Lower case alone does not make these equal.
    @Test(arguments: [("Straße", "STRASSE"), ("STRASSE", "Straße"), ("λόγος", "ΛΌΓΟΣ")])
    func capitalsOfTheSameName(name: String, used: String) async throws {
        let parts = try changed(try book(formula: "\(used)+1"), "xl/workbook.xml", "\"Dead\"", "\"\(name)\"")
        try await withBook(parts) { book in
            let plan = try book.plan(names: [name], links: [])
            #expect(try await book.write(plan).differences == [L2Difference(part: sheet, check: .definedNames)])
            #expect(try await comparison(book, plan).result.nameDifferences.map(\.kind) == [.used])
        }
    }

    /// `й` as one character and as two, both ways.
    @Test func accentsApartAreTheSameName() async throws {
        let forms = ["\u{439}", "\u{438}\u{306}"]
        for (name, used) in [(forms[0], forms[1]), (forms[1], forms[0])] {
            let parts = try changed(try book(formula: "Кра\(used)+1"), "xl/workbook.xml", "\"Dead\"", "\"КРА\(name)\"")
            try await withBook(parts) { book in
                let report = try await book.write(try book.plan(names: ["КРА\(name)"], links: []))
                #expect(report.differences == [L2Difference(part: sheet, check: .definedNames)])
            }
        }
    }

    @Test(arguments: [
        ("\u{1}\u{0}Dead\u{0}", false, true), ("\u{0}DEAD!", true, true), ("xDead", true, false),
        ("Live", false, false),
        // markup, but no formulas: the search of a control still finds the word
        ("<x xmlns=\"urn:x\">Dead</x>", false, true), ("<x xmlns=\"urn:x\">Live</x>", false, false),
    ])
    func aControlHoldsTheNamesInIt(_ text: String, isWide: Bool, isRefused: Bool) async throws {
        var control = PackagePart("xl/activeX/activeX1.bin", "")
        // from an odd offset too
        control.data = isWide ? [7] + text.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] } : Array(text.utf8)
        var parts = try changed(
            parts(), "[Content_Types].xml", "</Types>",
            #"<Default Extension="bin" ContentType="application/vnd.ms-office.activeX"/></Types>"#)
        parts.append(control)
        try await withBook(parts) { book in
            let report = try await book.write(try book.plan(names: ["Dead"], links: []))
            let part = PartName(rawValue: "/xl/activeX/activeX1.bin")
            #expect(report.differences == (isRefused ? [L2Difference(part: part, check: .definedNames)] : []))
        }
    }

    @Test(arguments: [("Dead", true), ("S!Dead", true), ("dead", true), ("Live", false), ("Dead1", false)])
    func aLinkedPropertyHoldsItsName(_ target: String, isRefused: Bool) async throws {
        let custom = PackagePart(
            "docProps/custom.xml",
            #"<Properties xmlns="\#(main)officeDocument/2006/custom-properties" "#
                + #"xmlns:vt="\#(main)officeDocument/2006/docPropsVTypes"><property fmtid="{D}" pid="2" name="Dead" "#
                + #"linkTarget="\#(target)"><vt:lpwstr>Dead</vt:lpwstr></property></Properties>"#)
        // the word elsewhere in the properties is no use of the name
        let app = PackagePart(
            "docProps/app.xml",
            #"<Properties xmlns="\#(main)officeDocument/2006/extended-properties"><Company>Dead</Company></Properties>"#
        )
        try await withBook(parts() + [custom, app]) { book in
            let report = try await book.write(try book.plan(names: ["Dead"], links: [1]))
            let part = PartName(rawValue: "/docProps/custom.xml")
            #expect(report.differences == (isRefused ? [L2Difference(part: part, check: .definedNames)] : []))
        }
    }

    /// Queries in a part Excel would call `item1.xml`.
    @Test(arguments: ["queries", "sub/data", "itemProps1"])
    func queriesAreFoundUnderAnyName(_ name: String) async throws {
        let fixture = try await Subject(Fixtures.url("NAME-001/neg_power_query.xlsx"))
        let queries = try fixture.package.stream(PartName(rawValue: "/customXml/item1.xml")).readAll(maxBytes: 1 << 24)
        var part = PackagePart("customXml/\(name).xml", "")
        part.data = queries
        let parts = try changed(parts(), "xl/workbook.xml", "Dead", "InQuery") + [part]
        try await withBook(parts) { book in
            let report = try await book.write(try book.plan(names: ["InQuery"], links: []))
            let part = PartName(rawValue: "/customXml/\(name).xml")
            #expect(report.differences == [L2Difference(part: part, check: .definedNames)])
        }
    }

    /// A chart, a control and a project of macros wherever they lie and whatever they are called. nil: the type is that
    /// of the extension.
    static let hidden: [(name: String, type: String?, relationship: String?, encoding: String)] = [
        ("customXml/chart1.xml", nil, "chart", ""), ("customXml/chart1.dat", nil, "chart", ""),
        ("docProps/app.xml", nil, "chart", ""), ("xl/chart.dat", nil, nil, ""), ("xl/chart.dat", nil, "chart", "mark"),
        ("xl/chart.dat", nil, "chart", "16le"), ("xl/chart.dat", nil, "chart", "16be"),
        ("xl/chart.dat", nil, "chart", "blanks"), ("xl/chart.png", "image/png", "chart", ""),
        ("xl/chart.svg", "image/svg+xml", "chart", ""), ("customXml/itemProps1.xml", nil, nil, ""),
        ("xl/charts/activeX1.bin", nil, "chart", ""),
    ]

    @Test(arguments: hidden)
    func aChartIsReadWhereverItLies(
        _ name: String, type: String?, relationship: String?, encoding: String
    ) async throws {
        let text = #"<c:chartSpace xmlns:c="\#(main)drawingml/2006/chart"><c:f>Dead+[2]Data!$A$1</c:f></c:chartSpace>"#
        var chart = PackagePart(name, text)
        switch encoding {
        case "mark": chart.data = [0xEF, 0xBB, 0xBF] + chart.data
        case "16le": chart.data = [0xFF, 0xFE] + chart.data.flatMap { [$0, 0] }
        case "16be": chart.data = [0xFE, 0xFF] + chart.data.flatMap { [0, $0] }
        case "blanks": chart.data = [UInt8](repeating: 0x20, count: 9000) + chart.data
        default: break
        }
        var parts = try changed(
            parts(), "[Content_Types].xml", "</Types>",
            ["dat", "png", "svg", "bin"].map {
                #"<Default Extension="\#($0)" ContentType="\#(type ?? "application/octet-stream")"/>"#
            }.joined() + "</Types>")
        if let relationship {
            parts = try changed(
                parts, "xl/_rels/workbook.xml.rels", "</Relationships>",
                #"<Relationship Id="h" Type="\#(officeRels)/\#(relationship)" Target="/\#(name)"/></Relationships>"#)
        }
        try await withBook(parts + [chart]) { book in
            let part = PartName(rawValue: "/\(name)")
            let names = try await book.write(try book.plan(names: ["Dead"], links: [], forgotten: [part]))
            #expect(names.differences == [L2Difference(part: part, check: .definedNames)])
            // the number is that of another book now
            let both = try await book.write(try book.plan(names: ["Dead"], links: [1], forgotten: [part]))
            #expect(both.differences == [.definedNames, .linkTargets].map { L2Difference(part: part, check: $0) })
        }
    }

    /// What a part is called, and by what it is related, is no reason to pass it over: only its bytes are.
    @Test(
        arguments: [
            ("xl/media/image1.png", "image/png", "image"), ("xl/activeX/activeX1.png", "image/png", nil),
            ("docProps/thumbnail.jpeg", "image/jpeg", "thumbnail"), ("xl/media/image1.svg", "image/svg+xml", "image"),
            ("xl/printerSettings/printerSettings1.bin", spreadsheetType + "printerSettings", "printerSettings"),
            ("xl/customProperty1.bin", spreadsheetType + "customProperty", "customProperty"),
            ("customXml/item1.dat", "application/octet-stream", "customXml"),
            ("xl/fonts/font1.ttf", "font/ttf", "font"),
            ("xl/media/media1.wav", "audio/wav", "audio"),
            ("xl/embeddings/a.bin", spreadsheetType + "oleObject", "oleObject"),
            ("xl/strange.dat", "application/octet-stream", nil),
        ] as [(String, String, String?)])
    func aBinaryPartIsSearchedWhateverItIsCalled(_ name: String, _ type: String, _ relationship: String?) async throws {
        var source = try changed(
            parts(), "[Content_Types].xml", "</Types>",
            #"<Override PartName="/\#(name)" ContentType="\#(type)"/></Types>"#)
        if let relationship {
            source = try changed(
                source, "xl/_rels/workbook.xml.rels", "</Relationships>",
                #"<Relationship Id="b" Type="\#(officeRels)/\#(relationship)" Target="/\#(name)"/></Relationships>"#)
        }
        let part = PartName(rawValue: "/\(name)")
        let compound: [UInt8] = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]
        var devmode = [UInt8](repeating: 0, count: 220)
        (devmode[65], devmode[68]) = (4, 220)
        let word = Array("\u{2} Dead ".utf8)
        for (bytes, isRefused) in [
            (word, true), (compound + word, true), (Array("BM".utf8) + word, true), ([1, 0, 0, 0] + word, true),
            // no name is cut where one reading ends and the next begins
            ([UInt8](repeating: 1, count: 1 << 20 - 4) + word, true),
            ([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + word, false), ([0x50, 0x4B, 3, 4] + word, false),
            (devmode + word, relationship != "printerSettings"), ([], false),
        ] {
            var binary = PackagePart(name, "")
            binary.data = bytes
            try await withBook(source + [binary]) { book in
                let report = try await book.write(try book.plan(names: ["Dead"], links: [], forgotten: [part]))
                let expected = isRefused ? [L2Difference(part: part, check: .definedNames)] : []
                #expect(report.differences == expected, "\(bytes.prefix(12))")
            }
        }
    }

    /// Data of the user and drawings: words are no formulas there, and a drawing may have a DTD.
    @Test(arguments: [
        ("customXml/item1.xml", #"<list xmlns="urn:x" link="Dead" location="Dead"><f>Dead</f>[2]</list>"#),
        ("xl/media/image1.svg", #"<svg xmlns="http://www.w3.org/2000/svg" link="Dead">Dead</svg>"#),
        ("xl/media/image1.svg", #"<?xml version="1.0"?><!DOCTYPE svg PUBLIC "a" "b"><svg link="Dead"/>"#),
        ("xl/media/image1.svg", ""), ("customXml/item1.xml", ""),
    ])
    func dataOfTheUserMentionsNothing(_ name: String, _ text: String) async throws {
        let part = PartName(rawValue: "/\(name)")
        let parts = try changed(
            parts(), "[Content_Types].xml", "</Types>",
            #"<Default Extension="svg" ContentType="image/svg+xml"/></Types>"#)
        let linked = try changed(
            parts, "xl/_rels/workbook.xml.rels", "</Relationships>",
            "<Relationship Id=\"rIdData\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/"
                + "relationships/\(name.hasSuffix("svg") ? "image" : "customXml")\" Target=\"/\(name)\"/>"
                + "</Relationships>")
        // of a part nothing leads to nobody knows whose data it is
        for (parts, isRefused) in [(linked, false), (parts, text.contains("Dead</"))] {
            try await withBook(parts + [PackagePart(name, text)]) { book in
                let report = try await book.write(
                    try book.plan(names: ["Dead"], links: [1], forgotten: text.isEmpty ? [part] : []))
                #expect(report.differences.isEmpty != isRefused)
            }
        }
    }

    /// Without a plan too: the number moved, and the chart leads to the same book.
    @Test(arguments: ["xl/charts/activeX1.bin", "xl/charts/chart2.xml"])
    func aChartWithTheNameOfAControlIsTheSame(_ name: String) async throws {
        let text = #"<c:chartSpace xmlns:c="\#(main)drawingml/2006/chart"><c:f>[2]Data!$A$1</c:f></c:chartSpace>"#
        let part = PartName(rawValue: "/\(name)")
        var source =
            try changed(
                parts(), "xl/_rels/workbook.xml.rels", "</Relationships>",
                #"<Relationship Id="h" Type="\#(officeRels)/chart" Target="/\#(name)"/></Relationships>"#)
            + [PackagePart(name, text)]
        source = try changed(
            source, "[Content_Types].xml", "</Types>",
            #"<Default Extension="bin" ContentType="application/octet-stream"/></Types>"#)
        let hooks = damage(name, "[2]", "[1]")
        try await withBook(source) { book in
            // the edit by numbers reads XML of any name; here the copy is changed by hand
            let plan = try book.plan(names: ["Dead"], links: [1], forgotten: [part])
            #expect(try await comparison(book, plan, hooks).result.outcome == .same)
            #expect(try await comparison(book, plan).result.outcome == .different)
        }
    }

    /// Broken data is a doubt, and so is a part of the workbook without a byte.
    @Test(arguments: [("customXml/item1.xml", "<a><b></a>"), ("xl/charts/chart2.xml", "")])
    func whatIsBrokenIsUnreadable(_ name: String, _ text: String) async throws {
        let part = PartName(rawValue: "/\(name)")
        try await withBook(parts() + [PackagePart(name, text)]) { book in
            let plan = try book.plan(names: ["Dead"], links: [], forgotten: [part])
            #expect(try await book.write(plan).differences == [L2Difference(part: part, check: .unreadable)])
        }
    }

    /// A part above the limit of the ratio: copied, it is not read; written by us, it is.
    @Test func onlyWrittenPartsAreReadWithoutTheLimits() async throws {
        let text = #"<x xmlns="urn:x"><y>\#(String(repeating: " ", count: 4 << 20))</y></x>"#
        var bomb = PackagePart("xl/charts/other.xml", "")
        bomb.data = Array(text.utf8).withUnsafeBytes { Deflater.compress($0) }
        (bomb.method, bomb.declaredSize, bomb.crc) = (8, text.utf8.count, UInt32(crc32(Array(text.utf8))))
        #expect(!ReadLimits().acceptsRatio(uncompressed: Int64(text.utf8.count), compressed: Int64(bomb.data.count)))
        let part = PartName(rawValue: "/xl/charts/other.xml")
        try await withBook(parts() + [bomb]) { book in
            let plan = try book.plan(names: ["Dead"], links: [], forgotten: [part])
            #expect(try await book.write(plan).differences == [L2Difference(part: part, check: .unreadable)])
        }
        var plain = bomb
        (plain.data, plain.method, plain.declaredSize, plain.crc) = (Array(text.utf8), 0, nil, nil)
        try await withBook(parts() + [plain]) { book in
            let plan = try book.plan(names: ["Dead"], links: [], forgotten: [part])
            var hooks = damage { _ in }
            hooks.written = { url in
                do {
                    let file = try ReadOnlyFile(url: url)
                    let index = try ZipArchiveReader.read(file, limits: ReadLimits())
                    let package = ZipPackage(
                        file: file, index: index, limits: ReadLimits(), budget: DecompressionBudget(limit: .max))
                    let copy = try index.entries.map { entry -> PackagePart in
                        if entry.part == part { return bomb }
                        var part = PackagePart(entry.entryName, "")
                        part.data = try package.stream(try #require(entry.part)).readAll(maxBytes: 1 << 24)
                        return part
                    }
                    try Data(zip(copy)).write(to: url)
                } catch {
                    Issue.record("\(error)")
                }
            }
            #expect(try await book.write(plan, hooks: hooks).passed)
        }
    }

    // MARK: the same copies without a plan (`xlopt validate`, T15)

    /// What the comparison of the two books says about the copy as `hooks` leave it, whether L2 refuses it or not.
    private func comparison(
        _ book: Subject, _ plan: ExecutionPlan, _ hooks: Executor.Hooks = Executor.Hooks()
    ) async throws -> BookComparisonAnswer {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let kept = folder.appending(path: "kept.\(book.url.pathExtension)")
        var hooks = hooks
        let written = hooks.written
        hooks.written = { url in
            written(url)
            do { try FileManager.default.copyItem(at: url, to: kept) } catch { Issue.record("\(error)") }
        }
        _ = try await book.write(plan, hooks: hooks)
        let copy = await preflight(kept, limits: ReadLimits(), log: QuietLog())
        return try #require(try await BookComparison.answer(source: book.gate, copy: copy))
    }

    @Test func aRightCopyIsTheSameWithoutAPlan() async throws {
        try await withBook { book in
            let answer = try await comparison(book, try book.plan(names: ["Dead"], links: [1]))
            #expect(answer.result.outcome == .same, "\(answer.result)")
            #expect(answer.removed == RemovedList(names: [0], links: [1]))
            #expect(answer.result.partsSearched == 8)
            // names alone move no number, and links alone take no name
            let names = try await comparison(book, try book.plan(names: ["Dead"], links: []))
            #expect(names.result.outcome == .same && names.removed == RemovedList(names: [0], links: []))
        }
    }

    @Test(arguments: damages)
    func aDamagedCopyDiffersWithoutAPlan(_ change: Damage) async throws {
        try await withBook { book in
            let answer = try await comparison(
                book, try book.plan(names: ["Dead"], links: [1]), damage(change.part, change.find, change.put))
            #expect(answer.result.outcome == .different, "\(answer.result)")
        }
    }

    @Test func forgottenNumbersDifferWithoutAPlan() async throws {
        try await withBook { book in
            for name in [
                "charts/chart1.xml", "drawings/drawing1.xml", "drawings/vmlDrawing1.vml", "worksheets/sheet1.xml",
            ] {
                let part = PartName(rawValue: "/xl/\(name)")
                let result = try await comparison(
                    book, try book.plan(names: ["Dead"], links: [1], forgotten: [part])
                ).result
                #expect(result.outcome == .different)
                let isSheet = part == sheet
                #expect(result.sheetDifferences == (isSheet ? [L2Difference(part: part, check: .linkTargets)] : []))
                #expect(
                    result.partDifferences == (isSheet ? [] : [BookPartDifference(part: part, kind: .linkTargets)]))
            }
        }
    }

    /// LINK-001 missed a chart in an unusual place: its old number leads to another book, or to none when the link it
    /// uses is gone. The writer refuses the copy, and `validate` finds it by itself.
    @Test(
        arguments: [
            ("pos_chart_shift.xlsx", [1], "/customXml/chart1.xml"),
            ("pos_chart_custom_xml.xlsx", [1], "/customXml/chart1.xml"),
            ("pos_chart_custom_xml.xlsx", [1, 2], "/customXml/chart1.xml"),
            ("pos_chart_data.xlsx", [1], "/xl/data/chart.dat"), ("pos_chart_data.xlsx", [2], "/xl/data/chart.dat"),
            ("neg_chart_data_utf16.xlsx", [1], "/xl/data/chart.dat"),
            ("neg_chart_data_utf16.xlsx", [2], "/xl/data/chart.dat"),
            ("neg_user_data.xlsx", [1], "/customXml/item1.xml"), ("neg_user_data.xlsx", [2], "/customXml/item1.xml"),
        ] as [(String, Set<Int>, String)])
    func aForgottenNumberOfAnUnusualPartIsCaught(_ fixture: String, links: Set<Int>, name: String) async throws {
        let subject = try await Subject(Fixtures.url("LINK-001/\(fixture)"))
        let part = PartName(rawValue: name)
        let plan = try subject.plan(names: [], links: links, forgotten: [part])
        let report = try await subject.write(plan)
        #expect(report.differences == [L2Difference(part: part, check: .linkTargets)])
        let result = try await comparison(subject, plan).result
        #expect(result.outcome == .different)
        #expect(result.partDifferences == [BookPartDifference(part: part, kind: .linkTargets)])
    }

    @Test(arguments: used)
    func aRemovedNameInUseIsNamedWithoutAPlan(_ fixture: String, name: String, part: String) async throws {
        let subject = try await Subject(Fixtures.url("NAME-001/\(fixture)"))
        let result = try await comparison(subject, try subject.plan(names: [name], links: [])).result
        #expect(result.outcome == .different && !result.nameDifferencesGoOn)
        #expect(result.partDifferences == [] && result.sheetDifferences == [])
        let found = try #require(result.nameDifferences.first)
        #expect(
            result.nameDifferences.count == 1 && found.kind == .used && name.hasSuffix(found.name.value), "\(result)")
        if !part.isEmpty { #expect(found.part.rawValue == part) }
    }

    /// A project the source gives and the copy does not proves nothing.
    @Test func aProjectOnlyTheSourceGivesIsUnreadable() async throws {
        for (fixture, name, part) in [
            ("neg_vba_names.xlsm", "Plain", "xl/vbaProject.bin"),
            ("neg_power_query.xlsx", "Plain", "customXml/item1.xml"),
        ] {
            let subject = try await Subject(Fixtures.url("NAME-001/\(fixture)"))
            let report = try await subject.write(
                try subject.plan(names: [name], links: []),
                hooks: damage { parts in
                    let index = try #require(parts.firstIndex { $0.name == part })
                    parts[index].data.removeLast(parts[index].data.count / 2)
                })
            #expect(report.differences == [L2Difference(part: PartName(rawValue: "/\(part)"), check: .unreadable)])
        }
    }

    @Test func aCancelledTaskIsNoDifference() async throws {
        try await withBook { book in
            let plan = try book.plan(names: ["Dead"], links: [1])
            let url = book.url
            let gate = book.gate
            let isCancelled = await Task { () -> Bool in
                withUnsafeCurrentTask { $0?.cancel() }
                do {
                    _ = try await L2Validator.validate(result: try ReadOnlyFile(url: url), source: gate, plan: plan)
                    return false
                } catch {
                    return error as? L2Error == .cancelled
                }
            }.value
            #expect(isCancelled)
        }
    }
}

// MARK: - the search

@Suite struct L2FormulaTests {
    private func scan(_ formula: String) -> (words: [String], numbers: [UInt32]) {
        var words: [String] = []
        var numbers: [UInt32] = []
        Array(formula.utf8).withUnsafeBufferPointer { bytes in
            L2Formula.scan(
                bytes, word: { words.append(String(decoding: bytes[$0], as: UTF8.self)) },
                number: { number, range in
                    #expect(UInt32(String(decoding: bytes[range], as: UTF8.self)) == number)
                    numbers.append(number)
                })
        }
        return (words, numbers)
    }

    static let formulas: [(String, words: [String], numbers: [UInt32])] = [
        ("[2]Data!A1+Rate", ["Rate"], [2]), ("'[2]My ''Data'''!A1", [], [2]), ("[3]!Name1", [], [3]),
        ("[0]!Rate", ["Rate"], [0]), ("[2]A:B!C1", [], [2]), ("[2]'My Data'!A1", [], [2]),
        (#""[2]Data!A1"&[1]S!A1"#, ["2", "Data", "A1"], [1]), ("Tab1[2]", ["Tab1"], []),
        ("Tab1[[#All],[2]]", ["Tab1"], []),
        ("Tab1[It'[2']!x]+Rate", ["Tab1", "Rate"], []), ("window [65]", ["window"], []), ("[2]", [], []),
        (#"INDIRECT("Rate")"#, ["INDIRECT", "Rate"], []),
        (#"INDIRECT("'S 1'!Rate")"#, ["INDIRECT", "S", "1", "Rate"], []),
        ("Sheet1!Rate", ["Rate"], []), ("'Rate'!A1", ["A1"], []), ("S1:S2!A1:B2", ["S1", "A1", "B2"], []),
        ("SUM(Start1:'Лист1'!B5)", ["SUM", "Start1", "B5"], []),
        ("SUM(Лист1!B1:Start1)", ["SUM", "B1", "Start1"], []),
        ("SUM(Rate:Sheet1!B5)", ["SUM", "Rate", "B5"], []), ("[1]Rate:Sheet1!B5", [], [1]),
        ("'Rate:Sheet1'!B5+'[1]Rate:S'!x", ["B5"], [1]), ("Tab['#]+Rate+'!S'!A1", ["Tab", "Rate", "A1"], []),
        (#"Tab[5"]&Rate"#, ["Tab", "Rate"], []),
        ("#REF!+[2]S!#REF!", [], [2]), ("SUM([1]S!A1:[1]S!A9,Итог)", ["SUM", "Итог"], [1, 1]),
        ("[1]!'''\u{44F}'''", [], [1]), ("[99999999999]S!A1", [], []), ("[1]S!A1&\"open", [], [1]),
        ("'open [1]S!A1", [], []), ("", [], []),
        ("#N/A+Rate", ["Rate"], []), ("#Rate", ["Rate"], []),
        ("\u{A0}[1]S!Rate+\u{3000}Rate\u{A0}", ["Rate"], [1]), ("#DIV/0!+[1]S!A1", [], [1]),
    ]

    @Test(arguments: formulas)
    func findsWordsAndNumbers(_ formula: String, words: [String], numbers: [UInt32]) {
        let found = scan(formula)
        #expect(found.words == words)
        #expect(found.numbers == numbers)
    }

    /// What L2 finds the module finds too, or a right copy would be refused; and every number that is edited is one
    /// L2 knows. The pieces are put together at random.
    @Test func findsNoMoreThanTheModule() {
        let pieces = [
            "[1]", "[2]", "[0]", "Data", "!", "'", "''", "\"", "Rate", "Итог", ":", "+", "(", ")", "[", "]", "#REF!",
            "#", ",", " ", "$A$1", "Tab", "@", "'My Data'!", "[3]S!", "é", "\u{A0}", "1.5",
        ]
        var generator = SystemRandomNumberGenerator()
        var links = 0
        for _ in 0..<60_000 {
            let formula = (0..<Int.random(in: 1...8, using: &generator)).map { _ in
                pieces.randomElement(using: &generator) ?? ""
            }.joined()
            let balanced =
                formula.count(where: { $0 == "'" }) % 2 == 0 && formula.count(where: { $0 == "\"" }) % 2 == 0
            let found = scan(formula)
            var known: Set<[UInt8]> = []
            NameBody.words(of: formula) { known.insert(NameKey.of(String(decoding: $0, as: UTF8.self))) }
            var plain = formula
            plain.withUTF8 { bytes in
                NameBody.plainWords(of: bytes) { known.insert(NameKey.of(String(decoding: $0, as: UTF8.self))) }
            }
            for word in found.words {
                #expect(known.contains(NameKey.of(word)), "\(word) in \(formula)")
            }
            let brackets = BracketNumber.all(in: formula)
            #expect(Set(found.numbers).isSubset(of: brackets.map(\.number)), "\(formula)")
            guard balanced else { continue }
            links += found.numbers.count
        }
        #expect(links > 1_000)
    }

    /// The module moves the number after a no-break space; a copy where it stayed would lead to another workbook.
    @Test func aLinkAfterANoBreakSpaceIsRefused() async throws {
        var parts = parts()
        let chart = "xl/charts/chart1.xml"
        let index = try #require(parts.firstIndex { $0.name == chart })
        parts[index].data = Array(
            String(decoding: parts[index].data, as: UTF8.self).replacing(
                "<c:f>[3]Data", with: "<c:f>1+\u{A0}[3]Data"
            ).utf8)
        try await withBook(parts) { book in
            let plan = try book.plan(names: ["Dead"], links: [1])
            #expect(try await book.write(plan).differences == [])
            let report = try await book.write(plan, hooks: damage(chart, "\u{A0}[2]Data", "\u{A0}[3]Data"))
            #expect(report.differences.map(\.check) == [.linkTargets])
        }
    }

    /// In a formula Excel can read both see the same numbers.
    @Test func numbersAreThoseTheModuleEdits() {
        let operands = [
            "[1]S!A1", "'[2]My ''Data'''!$A$1:$B$2", "[3]!Name", "[0]!Own", "[2]A:B!C1", "'[12]A B:C D'!A1", "Tab1[2]",
            "Tab1[[#All],[2]:[3]]", "[4]!Tab1[2]", "\"[1]S!A1\"", "\"'\"", "\"\"\"[1]!\"", "'It''s [1]'!A1", "#REF!",
            "[1]S!#REF!", "SUM([1]S!A1,[2]Итог!A1)", "{1,2}", "Итог", "-1.5E+3", "[1]S!A1#", "@[3]S!A:A", "S:T!A1",
            "[5]S.1!A1", "[6]S_1!Имя",
        ]
        let operators = ["+", "-", "*", "/", "^", "&", "=", "<>", "<=", ",", " ", ":", ";", "\n"]
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<20_000 {
            var formula = operands.randomElement(using: &generator) ?? ""
            for _ in 0..<Int.random(in: 0...4, using: &generator) {
                formula += operators.randomElement(using: &generator) ?? ""
                formula += operands.randomElement(using: &generator) ?? ""
            }
            let edited = BracketNumber.all(in: formula).filter { $0.meaning == .link }.map(\.number)
            #expect(scan(formula).numbers == edited, "\(formula)")
        }
    }

    @Test func knowsEveryPlaceThatIsEdited() {
        #expect(Set(FormulaPlaces.texts).isSubset(of: L2Places.texts))
        #expect(Set(FormulaPlaces.attributes.map(\.name)).isSubset(of: L2Places.attributes))
    }

    @Test func namesCompareWithoutCase() {
        func contains(_ name: String, _ text: String) -> Bool {
            RemovedNames([RemovedNames.hash(of: name)]).areMentioned(in: text)
        }
        for scalar in (0x20..<0x530).compactMap(Unicode.Scalar.init) {
            let name = "a\(scalar)"
            #expect(
                RemovedNames.hash(of: name) == RemovedNames.hash(of: name.lowercased()), "\(scalar.value)")
            #expect(RemovedNames.hash(of: name) != RemovedNames.hash(of: "a\u{4E00}"))
        }
        #expect(contains("МоёИмя", "x = МОЁИМЯ + 1"))
        #expect(contains("Rate", "Range(\"RATE\")"))
        #expect(!contains("Rate", "Rates RateX"))
        for (name, text) in [
            ("Straße", "STRASSE"), ("STRASSE", "straße"), ("STRAẞE", "Strasse"), ("Λόγος", "ΛΌΓΟΣ"),
            ("λόγοσ", "Λόγος"), ("İl", "il"),
        ] {
            #expect(contains(name, text), "\(name) \(text)")
        }
        #expect(!contains("Straße", "Strase"))
    }

    /// The same names are one for the module and for L2: were L2 weaker, a mistake of the module would pass; were it
    /// stronger, it would refuse a right copy. Bytes are compared: two strings in Swift are equal if they only look so.
    @Test func foldsAsTheModule() {
        var seen: [[UInt8]: [UInt8]] = [:]
        var back: [[UInt8]: [UInt8]] = [:]
        for scalar in (0x20..<0x1_FFFF).compactMap(Unicode.Scalar.init) {
            for text in ["\(scalar)", "i\(scalar)\u{301}"] {
                for form in [text, text.uppercased(), text.lowercased()] {
                    let folds = [
                        (NameKey.of(form), Array("\(L2Fold.of(form)) \(RemovedNames.hash(of: form))".utf8)),
                        ([0] + NameKey.ofBinary(form), [0] + Array(L2Fold.ofBinary(form).utf8)),
                    ]
                    for (key, fold) in folds {
                        if seen.updateValue(fold, forKey: key) ?? fold != fold {
                            Issue.record("weaker \(scalar.value)")
                        }
                        if back.updateValue(key, forKey: fold) ?? key != key {
                            Issue.record("stronger \(scalar.value)")
                        }
                    }
                }
            }
        }
    }

    // MARK: translation

    @Test func aRightCopyReadsAsTheSource() throws {
        func part(_ number: Int) -> PartName { PartName(rawValue: "/xl/externalLinks/externalLink\(number).xml") }
        let all = [part(1), part(2), part(2), part(4)]
        let targets = try #require(LinkTargets(source: all, copy: Array(all[1...]), removed: [1]))
        func translated(_ raw: String) -> String {
            let bytes = Array(raw.utf8)
            return String(decoding: bytes.withUnsafeBufferPointer(targets.translated) ?? bytes, as: UTF8.self)
        }
        #expect(translated("[1]S!A1+[3]S!A1") == "[2]S!A1+[4]S!A1")
        // 4 was a link and is none; 9 never was
        #expect(translated("[4]S!A1+[9]S!A1+[0]!X") == "[-]S!A1+[9]S!A1+[0]!X")
        #expect(
            translated("&apos;[1]It&apos;&apos;s&apos;!A1&amp;&quot;[1]S!&quot;")
                == "&apos;[2]It&apos;&apos;s&apos;!A1&amp;&quot;[1]S!&quot;")
        #expect(translated("&#91;1]S!A1") == "&#91;2]S!A1")
        #expect(translated("<![CDATA[[1]S!A1]]>&amp;1") == "<![CDATA[[2]S!A1]]>&amp;1")
        #expect(translated("<!-- [1]S! -->[1]S!A1") == "<!-- [1]S! -->[2]S!A1")
        #expect(targets.origin(of: 1) == .number(2))
        #expect(LinkTargets(source: all, copy: all, removed: [])?.isIdentity == true)
        #expect(LinkTargets(source: all, copy: Array(all[1...]), removed: [4]) == nil)
        #expect(LinkTargets(source: all, copy: Array(all[1...]), removed: [1, 9]) == nil)
        #expect(LinkTargets(source: all, copy: all, removed: [1]) == nil)
    }
}
