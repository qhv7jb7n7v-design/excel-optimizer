import Foundation
import Testing

@testable import XLCore
@testable import XLPackage

// L2 of conditional formatting (RANGE-003 §11; design 3.2, section 5.4; T27). The copies are made here from
// `expected.json` and by hand: the merging of the product takes no part.

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private let part = PartName(rawValue: "/xl/worksheets/sheet1.xml")

// MARK: - a sheet and its merged copy

private struct Expectation: Decodable {
    struct Sheet: Decodable {
        var removed: [Removed] = []
        var sqref: [String: String] = [:]
    }
    struct Removed: Decodable {
        let priority: Int
        init(from decoder: any Decoder) throws {
            var list = try decoder.unkeyedContainer()
            priority = try list.decode(Int.self)
        }
    }
    let offered: Bool
    var sheet: Sheet?
}

/// Rules that go and rules that get another range, both by position in the document.
private struct Merge {
    var removed: Set<Int> = []
    var ranges: [Int: String] = [:]
}

private struct FormatSheet {
    let markup: Markup
    let blocks: [Markup.Element]
    /// By block: the rules, numbered through the sheet.
    let rules: [[(number: Int, element: Markup.Element)]]

    init(_ bytes: [UInt8]) {
        markup = Markup(bytes)
        let end = markup.elements("sheetData").first?.range.upperBound ?? 0
        let rest = end..<bytes.count
        // direct children only: x14 and `mc:AlternateContent` hold elements of the same name
        let nested = (markup.elements("extLst", in: rest) + markup.elements("AlternateContent", in: rest)).map(\.range)
        blocks = markup.elements("conditionalFormatting", in: rest).filter { block in
            !nested.contains { $0.contains(block.range.lowerBound) && $0 != block.range }
        }
        var number = -1
        let markup = markup
        rules = blocks.map { block in
            markup.elements("cfRule", in: block.content).map { rule in
                number += 1
                return (number, rule)
            }
        }
    }

    func number(ofPriority priority: Int) -> Int? {
        rules.joined().first { markup.value("priority", of: $0.element) == String(priority) }?.number
    }

    func sqref(ofRule number: Int) -> String {
        for (block, rules) in zip(blocks, rules) where rules.contains(where: { $0.number == number }) {
            return markup.value("sqref", of: block) ?? ""
        }
        return ""
    }

    /// The plan of the merge and the copy written by it (RANGE-003 §7).
    func apply(_ merge: Merge) throws -> (copy: [UInt8], edits: [FormatBlockEdit]) {
        var edits: [FormatBlockEdit] = []
        var changes: [(Range<Int>, String)] = []
        for (index, block) in blocks.enumerated() {
            let old = try #require(markup.attribute("sqref", of: block))
            let oldText = String(decoding: markup.bytes[old.value], as: UTF8.self)
            var groups: [(sqref: String, rules: [Int])] = []
            for (ordinal, rule) in rules[index].enumerated() where !merge.removed.contains(rule.number) {
                let text = merge.ranges[rule.number] ?? oldText
                if let known = groups.firstIndex(where: { $0.sqref == text }) {
                    groups[known].rules.append(ordinal)
                } else {
                    groups.append((text, [ordinal]))
                }
            }
            if groups.count == 1, groups[0].rules.count == rules[index].count, groups[0].sqref == oldText { continue }
            edits.append(
                FormatBlockEdit(
                    block: index, rules: rules[index].count,
                    groups: groups.map { FormatGroup(sqref: $0.sqref, rules: $0.rules) }))
            let tag = Markup(Array(markup.bytes[block.tag]))
            let value =
                (old.value.lowerBound - block.range.lowerBound)..<(old.value.upperBound - block.range.lowerBound)
            let close = markup.bytes[block.content.upperBound..<block.range.upperBound]
            var text: [UInt8] = []
            for group in groups {
                text += tag.replacing([(value, group.sqref)])
                for ordinal in group.rules { text += markup.bytes[rules[index][ordinal].element.range] }
                text += close
            }
            changes.append((block.range, String(decoding: text, as: UTF8.self)))
        }
        return (markup.replacing(changes), edits)
    }
}

private struct Book {
    let sheet: [UInt8]
    let styles: L2Styles
    let related: L2Related
}

private func open(_ file: String) async throws -> Book {
    let result = await preflight(Fixtures.url("RANGE-003/\(file)"), limits: ReadLimits(), log: SilentLog())
    let context = try #require(result.context)
    let package = try #require(result.package)
    let main = try #require(result.format.mainPart)
    let styles = try L2Styles.part(graph: context.graph, mainPart: main)
    let stream = try package.stream(part)
    var bytes: [UInt8] = []
    var chunk = [UInt8](repeating: 0, count: 64 << 10)
    while case let count = try chunk.withUnsafeMutableBytes({ try stream.read(into: $0) }), count > 0 {
        bytes += chunk[..<count]
    }
    return Book(
        sheet: bytes, styles: try L2Styles.read(try styles.map { try package.stream($0) }, limits: ReadLimits()),
        related: try L2Areas.related(to: part, graph: context.graph, package: package, limits: ReadLimits()))
}

private func check(_ book: Book, copy: [UInt8], edits: [FormatBlockEdit]?) async throws -> [L2Difference] {
    try await DeclaredChanges.check(
        part, source: memory(book.sheet), copy: memory(copy), sourceStyles: book.styles, copyStyles: book.styles,
        related: book.related, edit: edits.map { SheetEdit(formats: $0) }, limits: ReadLimits())
}

// MARK: - fixtures

@Suite struct L2FormatFixtureTests {
    private static func expectations() throws -> [String: Expectation] {
        try JSONDecoder().decode(
            [String: Expectation].self, from: try Data(contentsOf: Fixtures.url("RANGE-003/expected.json")))
    }

    @Test func theCopiesOfTheReferencePass() async throws {
        var merged = 0
        // rules are found by priority here; `RANGE003WriteTests` checks the copy of the one left out
        for (file, expected) in try Self.expectations() where expected.offered && file != "pos_tied_elements.xlsx" {
            let book = try await open(file)
            let sheet = FormatSheet(book.sheet)
            var merge = Merge()
            for rule in expected.sheet?.removed ?? [] {
                merge.removed.insert(try #require(sheet.number(ofPriority: rule.priority)))
            }
            for (priority, sqref) in expected.sheet?.sqref ?? [:] {
                let named = try #require(Int(priority))
                merge.ranges[try #require(sheet.number(ofPriority: named))] = sqref
            }
            let (copy, edits) = try sheet.apply(merge)
            #expect(!edits.isEmpty, "\(file)")
            #expect(try await check(book, copy: copy, edits: edits) == [], "\(file)")
            #expect(try await check(book, copy: copy, edits: nil) == [], "\(file), without a plan")
            merged += 1
        }
        #expect(merged >= 14)
    }

    /// Kept duplicates joined anyway, by a plan that says so: only the comparison of rules can notice.
    @Test(arguments: [
        ("neg_rule_between.xlsx", 3), ("neg_base_cell_moves.xlsx", 2), ("neg_x14_between.xlsx", 3),
        ("neg_color_scale.xlsx", 2), ("neg_color_scale.xlsx", 3), ("neg_same_priority.xlsx", 2),
        ("neg_random.xlsx", 2), ("neg_unreadable_formula.xlsx", 2), ("neg_pivot.xlsx", 2),
        ("neg_differences.xlsx", 2), ("neg_differences.xlsx", 3), ("neg_differences.xlsx", 4),
        ("neg_alternate_content.xlsx", 2), ("pos_exact_copy.xlsx", 3),
    ])
    func aForcedMergeIsCaught(file: String, priority: Int) async throws {
        let book = try await open(file)
        let sheet = FormatSheet(book.sheet)
        let first = try #require(sheet.number(ofPriority: 1))
        // `neg_same_priority` has two rules with one priority: the duplicate is on other cells than rule 1
        let duplicate = try #require(sheet.number(ofPriority: priority))
        var merge = Merge(removed: [duplicate])
        let ranges = [sheet.sqref(ofRule: first), sheet.sqref(ofRule: duplicate)]
        if ranges[0] != ranges[1] { merge.ranges[first] = ranges.joined(separator: " ") }
        let (copy, edits) = try sheet.apply(merge)
        let found = try await check(book, copy: copy, edits: edits)
        #expect(!found.isEmpty && found.allSatisfy { $0.check == .formatRules }, "\(found)")
        if file != "neg_alternate_content.xlsx" {
            // a row, so not only the bytes
            #expect(try await check(book, copy: copy, edits: nil).contains { $0.row != nil })
        }
    }

    @Test func prioritiesOfPivotTablesAreRead() async throws {
        // the same merge passes as long as no pivot table names the rule
        let book = try await open("pos_fragments.xlsx")
        let sheet = FormatSheet(book.sheet)
        let second = try #require(sheet.number(ofPriority: 2))
        let first = try #require(sheet.number(ofPriority: 1))
        let (copy, edits) = try sheet.apply(Merge(removed: [second], ranges: [first: "A1:A6"]))
        #expect(try await check(book, copy: copy, edits: edits) == [])
        let named = Book(
            sheet: book.sheet, styles: book.styles, related: L2Related(areas: [], pivotPriorities: [2]))
        #expect(try await check(named, copy: copy, edits: edits).contains { $0.check == .formatRules })
    }
}

// MARK: - ranges in the words of the source

/// The plan is made from areas and writes `A:A` as `A1:A1048576`; the copy keeps the bytes of the source (T3).
@Suite struct L2FormatRangeTests {
    private static let whole = "A1:A1048576"

    private func differences(
        _ source: [String], _ copy: [String], _ edits: [FormatBlockEdit]
    ) async throws -> [L2Difference] {
        let styles = try styles()
        return try await DeclaredChanges.check(
            part, source: memory(document(source)), copy: memory(document(copy)), sourceStyles: styles,
            copyStyles: styles, related: L2Related(areas: [], pivotPriorities: []), edit: SheetEdit(formats: edits),
            limits: ReadLimits())
    }

    /// The second rule is a copy of the first and goes.
    private func pair(_ sqref: String) -> String { block(sqref, rule("A1&gt;5", 1), rule("A1&gt;5", 2)) }
    private func one(_ sqref: String) -> String { block(sqref, rule("A1&gt;5", 1)) }
    private func edit(_ sqref: String) -> [FormatBlockEdit] {
        [FormatBlockEdit(block: 0, rules: 2, groups: [FormatGroup(sqref: sqref, rules: [0])])]
    }

    @Test(arguments: [
        ("A:A", whole), ("$A:$A", whole), ("3:5", "A3:XFD5"), ("A:A C1", whole + " C1"), ("B2:A1", "A1:B2"),
        ("$A$1", "A1"), ("A1:A1", "A1"),
    ])
    func theWordsOfTheSourceAreAccepted(written: String, planned: String) async throws {
        #expect(try await differences([pair(written)], [one(written)], edit(planned)) == [])
        #expect(try await differences([pair(written)], [one(planned)], edit(planned)) == [], "as before")
    }

    @Test(arguments: [
        ("A:A", "$A:$A", whole),  // a third way to write the same cells
        ("A:A", "A1:$A$1048576", whole),
        ("A:A", "A:A", "A1:A1048575"),  // one cell less in the plan
        ("A1:A3", "A1:A3", "A1:A4"),
        ("A1:A3", "A1:A4", "A1:A3"),
        ("A1 C1", "A1 C1", "C1 A1"),  // another order
        ("A1&#32;C1", "A1&#32;C1", "A1 C1"),  // L2 reads bytes, and does not guess
    ])
    func anythingElseIsRefused(written: String, copied: String, planned: String) async throws {
        let found = try await differences([pair(written)], [one(copied)], edit(planned))
        #expect(found.contains { $0.check == .formatRules }, "\(found)")
    }

    @Test func theWordsBelongToTheirOwnBlockAndGroup() async throws {
        // two blocks for the same cells, each written in its own way
        let source = [pair("A:A"), block("$A:$A", rule("A1&lt;2", 3), rule("A1&lt;2", 4))]
        let edits = [0, 1].map {
            FormatBlockEdit(block: $0, rules: 2, groups: [FormatGroup(sqref: Self.whole, rules: [0])])
        }
        func copy(_ first: String, _ second: String) -> [String] {
            [one(first), block(second, rule("A1&lt;2", 3))]
        }
        #expect(try await differences(source, copy("A:A", "$A:$A"), edits) == [])
        #expect(try await !differences(source, copy("A:A", "A:A"), edits).isEmpty)
        #expect(try await !differences(source, copy("$A:$A", "$A:$A"), edits).isEmpty)

        // one block in two groups: only the group with the areas of the block may keep its words
        let two = [block("A:A", rule("A1&gt;5", 1), rule("A1&lt;2", 2)), block("B:B", rule("B1&lt;2", 3))]
        let split = [
            FormatBlockEdit(
                block: 0, rules: 2,
                groups: [
                    FormatGroup(sqref: Self.whole, rules: [0]), FormatGroup(sqref: "A1:B1048576", rules: [1]),
                ]), FormatBlockEdit(block: 1, rules: 1, groups: []),
        ]
        func groups(_ first: String, _ second: String) -> [String] {
            [one(first), block(second, rule("A1&lt;2", 2))]
        }
        #expect(try await differences(two, groups("A:A", "A1:B1048576"), split) == [])
        #expect(try await !differences(two, groups("A:A", "A:A"), split).isEmpty)
        #expect(try await !differences(two, groups("A1:B1048576", "A:A"), split).isEmpty)
    }
}

// MARK: - rules by hand

private let head =
    "<worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\" "
    + "xmlns:x14=\"http://schemas.microsoft.com/office/spreadsheetml/2009/9/main\" "
    + "xmlns:xm=\"http://schemas.microsoft.com/office/excel/2006/main\"><sheetData/>"

private let stylesXML =
    "<styleSheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><dxfs count=\"4\">"
    + "<dxf><fill><patternFill><bgColor rgb=\"FFFF0000\"/></patternFill></fill></dxf>"
    + "<dxf><fill><patternFill>\n<bgColor rgb='FFFF0000'></bgColor></patternFill></fill></dxf>"
    + "<dxf><font><b/></font></dxf><dxf><font><b/><i/></font></dxf></dxfs></styleSheet>"

private func styles(_ text: String = stylesXML) throws -> L2Styles {
    try L2Styles.read(MemoryByteSource(Array(text.utf8)), limits: ReadLimits())
}

private func block(_ sqref: String, _ rules: String...) -> String {
    "<conditionalFormatting sqref=\"\(sqref)\">\(rules.joined())</conditionalFormatting>"
}

private func rule(
    _ formula: String, _ priority: Int, type: String = "expression", _ attributes: String = "dxfId=\"0\""
) -> String {
    "<cfRule type=\"\(type)\" \(attributes) priority=\"\(priority)\"><formula>\(formula)</formula></cfRule>"
}

private func document(_ blocks: [String], extensions: String = "") -> [UInt8] {
    Array((head + blocks.joined() + extensions + "</worksheet>").utf8)
}

/// The rules alone, without a plan and without the bytes.
private func compare(
    _ old: [String], _ new: [String], extensions: String = "", pairLimit: Int = FormatZones.pairLimit,
    copyStyles: L2Styles? = nil
) throws -> [L2Difference] {
    let styles = try styles()
    return try FormatRules.differences(
        source: document(old, extensions: extensions), copy: document(new, extensions: extensions),
        sourceStyles: styles, copyStyles: copyStyles ?? styles, pivotPriorities: [], edits: nil, part: part,
        pairLimit: pairLimit, limits: ReadLimits())
}

@Suite struct L2FormatRuleTests {
    @Test func equalRulesInOnePieceOrInMany() throws {
        let pieces = [
            block("A1:A3", rule("A1&gt;5", 1)), block("A4:A6", rule("A4&gt;5", 2, "dxfId=\"1\" stopIfTrue=\"0\"")),
        ]
        #expect(try compare(pieces, [block("A1:A6", rule("A1&gt;5", 1))]) == [])
        // the base is the corner of the rectangle around the ranges, whatever their order
        #expect(try compare(pieces, [block("A4:A6 A1:A3", rule("A1&gt;5", 1))]) == [])
        #expect(try compare(pieces, [block("A4:A6 A1:A3", rule("A4&gt;5", 1))]).map(\.row) == [1, 4])
    }

    @Test func aRepeatGoesOnlyAfterTheSameRule() throws {
        let rules = [
            block("A1:B9", rule("A1&gt;5", 1)), block("A2:A3", rule("A2&lt;1", 2)), block("A3:B4", rule("A3&gt;5", 3)),
        ]
        #expect(try compare(rules, Array(rules.dropLast())) == [])
        #expect(try compare(rules, [rules[0], rules[2]]).map(\.row) == [2, 3])
        #expect(try compare(rules, [rules[1], rules[2]]).map(\.row) == [1, 2, 3, 5])
    }

    struct Tampering: Sendable, CustomTestStringConvertible {
        let name: String
        let find: String
        let put: String
        var testDescription: String { name }
    }

    private static let source = [
        block(
            "B2:C5",
            "<cfRule type=\"containsText\" dxfId=\"0\" priority=\"1\" operator=\"containsText\" text=\"x\" xr=\"1\">"
                + "<formula>NOT(ISERROR(SEARCH(\"x\",B2)))+$A$1+B$7+$D9</formula><other a=\"1\">t</other></cfRule>"),
        block(
            "B4:C9", rule("SUM(B4:C5,Data!A1,D:E,$3:4)&gt;Rate", 2, type: "cellIs", "dxfId=\"2\" operator=\"equal\"")),
        block("A1:D9", "<cfRule type=\"top10\" dxfId=\"3\" priority=\"3\" percent=\"1\" bottom=\"0\" rank=\"10\"/>"),
        block("A1:D9", "<cfRule type=\"aboveAverage\" dxfId=\"3\" priority=\"4\" aboveAverage=\"0\" stdDev=\"1\"/>"),
        block(
            "D1:D9",
            "<cfRule type=\"colorScale\" priority=\"5\"><colorScale><cfvo type=\"min\"/><cfvo type=\"max\"/>"
                + "<color rgb=\"FF000001\"/><color rgb=\"FF000002\"/></colorScale></cfRule>"),
        block("A1", "<cfRule type=\"future\" priority=\"6\" mode=\"1\"/>"),
    ]

    static let tamperings: [Tampering] = [
        .init(name: "type", find: "\"containsText\" dxfId", put: "\"beginsWith\" dxfId"),
        .init(name: "type of another class", find: "type=\"cellIs\"", put: "type=\"uniqueValues\""),
        .init(name: "format", find: "dxfId=\"0\"", put: "dxfId=\"2\""),
        .init(name: "format of a range rule", find: "dxfId=\"3\" priority=\"3\"", put: "dxfId=\"2\" priority=\"3\""),
        .init(name: "no such format", find: "dxfId=\"0\"", put: "dxfId=\"40\""),
        .init(name: "no format", find: "dxfId=\"0\" ", put: ""),
        .init(name: "order", find: "priority=\"1\"", put: "priority=\"7\""),
        .init(name: "tie", find: "priority=\"1\"", put: "priority=\"2\""),
        .init(name: "priority of a scale", find: "priority=\"5\"", put: "priority=\"9\""),
        .init(name: "stopIfTrue", find: "priority=\"1\"", put: "priority=\"1\" stopIfTrue=\"1\""),
        .init(name: "operator", find: "operator=\"equal\"", put: "operator=\"notEqual\""),
        .init(name: "text", find: "text=\"x\"", put: "text=\"y\""),
        .init(name: "percent", find: " percent=\"1\"", put: ""),
        .init(name: "bottom", find: "bottom=\"0\"", put: "bottom=\"1\""),
        .init(name: "rank", find: "rank=\"10\"", put: "rank=\"11\""),
        .init(name: "aboveAverage", find: " aboveAverage=\"0\"", put: ""),
        .init(name: "equalAverage", find: "stdDev", put: "equalAverage=\"1\" stdDev"),
        .init(name: "stdDev", find: "stdDev=\"1\"", put: "stdDev=\"2\""),
        .init(name: "timePeriod", find: "text=\"x\"", put: "text=\"x\" timePeriod=\"today\""),
        .init(name: "unknown attribute", find: "xr=\"1\"", put: "xr=\"2\""),
        .init(name: "string in a formula", find: "SEARCH(\"x\"", put: "SEARCH(\"X\""),
        .init(name: "function", find: "SUM(", put: "MAX("),
        .init(name: "relative address", find: ",B2)", put: ",B3)"),
        .init(name: "absolute address", find: "$A$1", put: "$A$2"),
        .init(name: "relative becomes absolute", find: ",B2)", put: ",$B$2)"),
        .init(name: "mixed address, row", find: "B$7", put: "B$8"),
        .init(name: "mixed address, column", find: "$D9", put: "$E9"),
        .init(name: "address on another sheet", find: "Data!A1", put: "Data!A2"),
        .init(name: "sheet", find: "Data!", put: "Date!"),
        .init(name: "whole columns", find: "D:E", put: "D:F"),
        .init(name: "whole rows", find: "$3:4", put: "$3:5"),
        .init(name: "defined name", find: "Rate", put: "Rates"),
        .init(name: "operator in a formula", find: "&gt;Rate", put: "&lt;Rate"),
        .init(name: "second formula", find: "Rate</formula>", put: "Rate</formula><formula>1</formula>"),
        .init(name: "child", find: "<other a=\"1\">", put: "<other a=\"2\">"),
        .init(name: "text of a child", find: ">t</other>", put: ">u</other>"),
        .init(name: "new child", find: "<other", put: "<more/><other"),
        .init(name: "extension of a rule", find: "<other", put: "<extLst><ext uri=\"1\"/></extLst><other"),
        .init(name: "scale colour", find: "FF000002", put: "FF000003"),
        .init(name: "scale point", find: "type=\"max\"", put: "type=\"num\""),
        .init(name: "unknown rule", find: "mode=\"1\"", put: "mode=\"2\""),
        .init(name: "one cell more", find: "B2:C5", put: "B2:C5 D5"),
        .init(name: "one cell less", find: "B2:C5", put: "B2:C4 B5"),
        .init(name: "range of a range rule", find: "sqref=\"A1:D9\"", put: "sqref=\"A1:D8\""),
        .init(name: "range of a scale", find: "D1:D9", put: "D1:D8 D9:D10"),
        .init(name: "pivot", find: "sqref=\"B2:C5\"", put: "sqref=\"B2:C5\" pivot=\"1\""),
        .init(name: "unknown attribute of a block", find: "sqref=\"B2:C5\"", put: "sqref=\"B2:C5\" more=\"1\""),
        .init(
            name: "extension of a block", find: "</conditionalFormatting>",
            put: "<extLst><ext uri=\"1\"/></extLst></conditionalFormatting>"),
        .init(
            name: "block lost",
            find: block(
                "B4:C9",
                rule(
                    "SUM(B4:C5,Data!A1,D:E,$3:4)&gt;Rate", 2, type: "cellIs",
                    "dxfId=\"2\" operator=\"equal\"")), put: ""),
        .init(name: "no priority", find: " priority=\"1\"", put: ""),
        .init(name: "comment in a rule", find: "<other", put: "<other><!-- --></other><other"),
    ]

    @Test(arguments: tamperings)
    func aChangedRuleIsCaught(tampering: Tampering) throws {
        let source = Self.source.joined()
        #expect(try compare(Self.source, Self.source) == [])
        let range = try #require(source.range(of: tampering.find))
        let copy = source.replacingCharacters(in: range, with: tampering.put)
        #expect(try !compare([source], [copy]).isEmpty)
        #expect(try !compare([copy], [source]).isEmpty)
    }

    /// What the plan names must be the bytes of the source, even where the rules would mean the same.
    @Test func aPlanIsCheckedByBytes() throws {
        let source = [block("A1:A3", rule("A1&gt;5", 1), rule("A1&lt;2", 2)), block("A4:A6", rule("A4&gt;5", 3))]
        let split = [block("A1:A6", rule("A1&gt;5", 1)), block("A1:A3", rule("A1&lt;2", 2))]
        let edits = [
            FormatBlockEdit(
                block: 0, rules: 2,
                groups: [FormatGroup(sqref: "A1:A6", rules: [0]), FormatGroup(sqref: "A1:A3", rules: [1])]),
            FormatBlockEdit(block: 1, rules: 1, groups: []),
        ]
        func differences(_ copy: [String], _ edits: [FormatBlockEdit]) throws -> [L2Difference] {
            let styles = try styles()
            return try FormatRules.differences(
                source: document(source), copy: document(copy), sourceStyles: styles, copyStyles: styles,
                pivotPriorities: [], edits: edits, part: part, limits: ReadLimits())
        }
        #expect(try differences(split, edits) == [])
        let difference = L2Difference(part: part, check: .formatRules)
        // equal in meaning, not in bytes
        let requoted = split.map { $0.replacing("dxfId=\"0\"", with: "dxfId='0'") }
        #expect(try compare(source, requoted) == [])
        #expect(try differences(requoted, edits) == [difference])
        let swapped = FormatBlockEdit(
            block: 0, rules: 2,
            groups: [FormatGroup(sqref: "A1:A6", rules: [1]), FormatGroup(sqref: "A1:A3", rules: [0])])
        #expect(try differences(split, [swapped, edits[1]]) == [difference])
        let outside = FormatBlockEdit(block: 0, rules: 2, groups: [FormatGroup(sqref: "A1:A6", rules: [0, 5])])
        #expect(try differences(split, [outside, edits[1]]) == [difference])
    }

    /// Excel's order of different rules with one priority depends on how many the sheet has: no change of such a
    /// sheet is right, though the list of every cell is the same and the plan and its bytes agree.
    @Test func aSheetWithDifferentRulesOfOnePriorityStays() throws {
        let styles = try styles()
        func differences(
            _ rules: [String], keeps: [Int], sqref: String = "A2:A3", rest: [String] = [], planned: Bool = true
        ) throws -> [L2Difference] {
            let edit = FormatBlockEdit(
                block: 0, rules: rules.count, groups: [FormatGroup(sqref: sqref, rules: keeps)])
            return try FormatRules.differences(
                source: document([block("A2:A3", rules.joined())] + rest),
                copy: document([block(sqref, keeps.map { rules[$0] }.joined())] + rest), sourceStyles: styles,
                copyStyles: styles, pivotPriorities: [], edits: planned ? [edit] : nil, part: part,
                limits: ReadLimits())
        }
        let caught = [L2Difference(part: part, check: .formatRules)]
        let (one, two) = (rule("$A$1&gt;5", 4), rule("$A$1&lt;2", 4))
        #expect(try differences([one, two, two, two], keeps: [0, 1]) == caught)
        #expect(try differences([one, two, two, two], keeps: [0, 1], planned: false) == caught)
        #expect(try differences([one, two, one], keeps: [0, 1]) == caught)
        // another range and nothing else: the cells it gets have the rules from another block
        #expect(
            try differences([one, two], keeps: [0, 1], sqref: "A2:A5", rest: [block("A4:A5", one + two)]) == caught)
        // a rule that is never compared is unlike any other
        let foreign = one.replacing("</cfRule>", with: "<extLst><ext uri=\"1\"/></extLst></cfRule>")
        #expect(try differences([one, one, foreign], keeps: [0, 2]) == caught)
        // the block itself is whole, and a repeat goes from another one
        func elsewhere(_ tied: String, _ after: String? = nil, planned: Bool = true) throws -> [L2Difference] {
            let (first, second) = (rule("$A$1&gt;7", 8), rule("$A$1&gt;7", 9))
            let edit = FormatBlockEdit(block: 0, rules: 2, groups: [FormatGroup(sqref: "D2:D3", rules: [0])])
            return try FormatRules.differences(
                source: document([block("D2:D3", first + second), tied]),
                copy: document([block("D2:D3", first), after ?? tied]), sourceStyles: styles, copyStyles: styles,
                pivotPriorities: [], edits: planned ? [edit] : nil, part: part, limits: ReadLimits())
        }
        #expect(try elsewhere(block("A2:A3", one + two)) == caught)
        #expect(try elsewhere(block("A2:A3", one + two), planned: false) == caught)
        #expect(try elsewhere(block("A2:A3", one + one)) == [])
        #expect(try elsewhere(block("A2:A3", one) + block("A2:A3", two)) == [])
        // the tie is in the copy alone
        #expect(!(try elsewhere(block("A2:A3", one + rule("$A$1&lt;2", 5)), block("A2:A3", one + two))).isEmpty)
        // only repeats share the priority
        #expect(try differences([one, one, rule("$A$1&lt;2", 5)], keeps: [0, 2]) == [])
        #expect(try differences([one, two, two], keeps: [0, 1, 2]) == [])
    }

    /// What RANGE-003 does in one pass past a repeat is right, but not on a sheet with a tie anywhere.
    @Test func aMergePastARepeatIsCaughtBesideATie() throws {
        let styles = try styles()
        let repeated = rule("A4&gt;5", 2)
        let edits = [
            FormatBlockEdit(block: 0, rules: 1, groups: [FormatGroup(sqref: "A1:A6", rules: [0])]),
            FormatBlockEdit(block: 1, rules: 2, groups: []),
        ]
        func differences(_ other: String, planned: Bool) throws -> [L2Difference] {
            try FormatRules.differences(
                source: document([block("A1:A3", rule("A1&gt;5", 1)), block("A4:A6", repeated + repeated), other]),
                copy: document([block("A1:A6", rule("A1&gt;5", 1)), other]), sourceStyles: styles, copyStyles: styles,
                pivotPriorities: [], edits: planned ? edits : nil, part: part, limits: ReadLimits())
        }
        let apart = block("C1:C3", rule("$A$1&gt;5", 7) + rule("$A$1&lt;2", 8))
        let tied = block("C1:C3", rule("$A$1&gt;5", 7) + rule("$A$1&lt;2", 7))
        for planned in [true, false] {
            #expect(try differences(apart, planned: planned) == [])
            #expect(try differences(tied, planned: planned) == [L2Difference(part: part, check: .formatRules)])
        }
    }

    /// The format of a rule is its content: the number may stay and the format change.
    @Test func theContentOfAFormatCounts() throws {
        let rules = [block("A1", rule("A1&gt;5", 1, "dxfId=\"2\""))]
        #expect(try compare(rules, rules) == [])
        let other = try styles(stylesXML.replacing("<font><b/></font>", with: "<font><u/></font>"))
        #expect(try compare(rules, rules, copyStyles: other).map(\.row) == [1])
        let text = try styles(stylesXML.replacing("<font><b/></font>", with: "<font><b/>x</font>"))
        #expect(try compare(rules, rules, copyStyles: text).map(\.row) == [1])
    }

    private static func extended(_ attributes: String, _ sqref: String) -> String {
        "<extLst><ext uri=\"1\"><x14:conditionalFormattings><x14:conditionalFormatting>"
            + "<x14:cfRule type=\"expression\" \(attributes)><xm:f>A1</xm:f></x14:cfRule><xm:sqref>\(sqref)</xm:sqref>"
            + "</x14:conditionalFormatting></x14:conditionalFormattings></ext></extLst>"
    }

    @Test func rulesOfExtensionsKeepTheirPlace() throws {
        let pieces = [block("A1:A3", rule("A1&gt;5", 1)), block("A4:A6", rule("A4&gt;5", 3))]
        let joined = [block("A1:A6", rule("A1&gt;5", 1))]
        #expect(try compare(pieces, joined, extensions: Self.extended("priority=\"2\"", "C1")) == [])
        #expect(try compare(pieces, joined, extensions: Self.extended("priority=\"2\"", "A5")).map(\.row) == [5])
        #expect(try compare(pieces, joined, extensions: Self.extended("priority=\"4\"", "A5")) == [])
        // no priority and no main rule: its place in the order is unknown, so nothing may move past it
        #expect(try compare(pieces, joined, extensions: Self.extended("id=\"{1}\"", "A5")).map(\.row) == [5])
        #expect(try compare(pieces + joined, joined + joined, extensions: Self.extended("id=\"{1}\"", "A2")) == [])
        // the pair of a main rule has the place of that rule
        let bar = block(
            "A4:A6",
            "<cfRule type=\"dataBar\" priority=\"9\"><extLst><ext uri=\"2\"><x14:id>{1}</x14:id></ext></extLst></cfRule>"
        )
        #expect(try compare(pieces + [bar], joined + [bar], extensions: Self.extended("id=\"{1}\"", "A4:A6")) == [])
        // x14 changed: the bytes of `extLst` tell it to the check of the sheet, the rules tell it here
        let styles = try styles()
        let changed = try FormatRules.differences(
            source: document(pieces, extensions: Self.extended("priority=\"2\"", "C1")),
            copy: document(pieces, extensions: Self.extended("priority=\"2\"", "C2")), sourceStyles: styles,
            copyStyles: styles, pivotPriorities: [], edits: nil, part: part, limits: ReadLimits())
        #expect(changed.map(\.row) == [1, 2])
    }

    @Test func whatCannotBeReadIsADifference() throws {
        let good = [block("A1", rule("A1", 1))]
        let broken = [
            block("#REF!", rule("A1", 1)), block("", rule("A1", 1)),
            block("A1", rule("A1", 1)).replacing(" sqref=\"A1\"", with: ""),
            block("A1", rule("A1", 1)).replacing("priority=\"1\"", with: "priority=\"-1\""), "<conditionalFormatting",
        ]
        for text in broken {
            #expect(try compare([text], good) == [L2Difference(part: part, check: .unreadable)], "\(text)")
            #expect(try compare(good, [text]) == [L2Difference(part: part, check: .unreadable)], "\(text)")
        }
    }

    /// Rules that stay the same are not written out for every zone.
    @Test func longFormulasOverManyZones() throws {
        let zones = (0..<4_000).map { "\(["A", "C", "E"][$0 % 3])\($0 + 1)" }.joined(separator: " ")
        let formula = "SUM(" + (1...500).map { "A\($0)" }.joined(separator: ",") + ")&gt;5"
        let source = (0..<200).map { rule(formula, $0 + 1) }
        #expect(try compare([block(zones, source.joined())], [block(zones, source[0])]) == [])
        let other = rule(formula.replacing("A500", with: "A501"), 1)
        #expect(try !compare([block(zones, source.joined())], [block(zones, other)]).isEmpty)
    }

    @Test func tooManyPairsAreRefused() throws {
        let rules = (1...20).map { block("A\($0):A\($0 + 20)", rule("A\($0)", $0)) }
        let areas = (1...20).map { [CellArea(firstRow: $0, firstColumn: 1, lastRow: $0 + 20, lastColumn: 1)] }
        // the analysis and L2 count alike: both versions together
        let work = FormatZones.pairs(of: areas + areas)
        #expect(try compare(rules, rules, pairLimit: work) == [])
        #expect(try compare(rules, rules, pairLimit: work - 1) == [L2Difference(part: part, check: .unreadable)])
        #expect(FormatZones.pairs(of: areas, limit: 5) > 5)
    }

    /// The product is refused before a rule is resolved, also for rules that depend on their whole range.
    @Test func aBlockOverTheLimitIsRefused() throws {
        let sqref = (1...100).map { "A\(2 * $0)" }.joined(separator: " ")
        let rules = (1...50).map { "<cfRule type=\"duplicateValues\" dxfId=\"0\" priority=\"\($0)\"/>" }.joined()
        let blocks = [block(sqref, rules)]
        // both versions: 2 × 100 × 50, then 100 bands with one group each, then the zone of 100 rules: once, because
        // the bands with nothing between them make every zone new
        #expect(try compare(blocks, blocks, pairLimit: 10_000 + 200 + 10_000) == [])
        #expect(try compare(blocks, blocks, pairLimit: 9_999) == [L2Difference(part: part, check: .unreadable)])
    }
}

// MARK: - parts

@Suite struct L2FormatPartTests {
    /// Every cell of a small sheet: the zones say the same as asking each range about it.
    @Test func zonesAreTheCellsTheyStandFor() {
        var state: UInt64 = 7
        func next(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(bound))
        }
        for _ in 0..<200 {
            let lists = (0..<(1 + next(6))).map { _ in
                (0..<(1 + next(3))).map { _ -> CellArea in
                    let (row, column) = (1 + next(8), 1 + next(8))
                    return CellArea(
                        firstRow: row, firstColumn: column, lastRow: row + next(4), lastColumn: column + next(4))
                }
            }
            func owners(_ row: Int, _ column: Int) -> [Int] {
                lists.indices.filter { index in
                    lists[index].contains {
                        $0.firstRow <= row && row <= $0.lastRow && $0.firstColumn <= column && column <= $0.lastColumn
                    }
                }
            }
            var sets: Set<[Int]> = []
            var work = 0
            let ending = FormatZones.sweep(FormatZones.groups(of: lists), limit: .max, work: &work) { zone in
                #expect(zone.owners == owners(zone.row, zone.column))
                sets.insert(zone.owners)
                return true
            }
            #expect(ending == .finished && work == FormatZones.pairs(of: lists))
            var expected: Set<[Int]> = []
            for row in 1...12 { for column in 1...12 { expected.insert(owners(row, column)) } }
            expected.remove([])
            #expect(sets == expected)
        }
    }

    @Test func aBandLikeTheOneAboveIsNotVisitedAgain() {
        let column = (1...1_000).map { CellArea(firstRow: $0, firstColumn: 1, lastRow: $0, lastColumn: 2) }
        var visits = 0
        var work = 0
        let ending = FormatZones.sweep(FormatZones.groups(of: [column]), limit: .max, work: &work) { _ in
            visits += 1
            return true
        }
        #expect(ending == .finished && visits == 1)
        // but it is counted: the ranges, then one active range in each band, then the one zone
        #expect(work == 1_000 + 1_000 + 1)
    }

    /// Units of work, not seconds: what is over the limit is refused before it is done.
    @Test func workIsCountedBeforeItIsDone() {
        let areas = (1...100).map { CellArea(firstRow: 2 * $0, firstColumn: 1, lastRow: 2 * $0, lastColumn: 1) }
        let rules = [[CellArea]](repeating: areas, count: 50)
        // the product alone: nothing was swept
        #expect(FormatZones.pairs(of: rules, limit: 4_999) == 5_000)
        #expect(FormatZones.groups(of: rules).map(\.owners) == [Array(0..<50)])
        // equal lists in different places are one group too
        #expect(FormatZones.groups(of: [areas, [], areas]).map(\.owners) == [[0, 2], [1]])

        // bands that all look the same cost their active ranges each
        let tall = (1...40).map { [CellArea(firstRow: 1, firstColumn: $0, lastRow: 300, lastColumn: $0)] }
        let pieces = (1...300).map { CellArea(firstRow: $0, firstColumn: 50, lastRow: $0, lastColumn: 50) }
        let whole = (40 + 300) + 300 * 41 + 41
        #expect(FormatZones.pairs(of: tall + [pieces]) == whole)
        let stopped = FormatZones.pairs(of: tall + [pieces], limit: 1_000)
        #expect(stopped > 1_000 && stopped <= 1_000 + 41)

        #expect(FormatZones.product([(.max, 2)]) == .max && FormatZones.product([(.max, 1), (1, 1)]) == .max)
        #expect(FormatZones.product([(3, 4), (5, 6)]) == 42)
    }

    @Test func aCancelledSweepEndsSoon() async {
        let result = await Task { () -> (ending: FormatZones.Ending, work: Int, set: Bool) in
            withUnsafeCurrentTask { $0?.cancel() }
            let rows = (1...2_000).map { CellArea(firstRow: $0, firstColumn: 1, lastRow: 4_000 - $0, lastColumn: 1) }
            var work = 0
            let ending = FormatZones.sweep(FormatZones.groups(of: rows.map { [$0] }), limit: .max, work: &work) { _ in
                true
            }
            var spent = 0
            return (ending, work, FormatZones.canonical(rows, limit: .max, work: &spent) { _ in })
        }.value
        #expect(result.ending == .cancelled && !result.set)
        #expect(result.work < 100_000)
    }

    @Test func theSameCellsGiveTheSameNumbers() {
        func numbers(_ text: String) -> [Int] {
            var numbers: [Int] = []
            var work = 0
            let areas = L2Reference.areas(Array(text.utf8)) ?? []
            #expect(FormatZones.canonical(areas, limit: .max, work: &work) { numbers.append($0) })
            var again = 0
            #expect(!FormatZones.canonical(areas, limit: work - 1, work: &again) { _ in })
            return numbers
        }
        #expect(numbers("A1:B4") == numbers("B3:B4 A1:A4 B1:B3"))
        #expect(numbers("A1:B2 D1:D2") == numbers("D1 D2 A1:A2 B1:B2"))
        #expect(Set(["A1:B2", "A1:B3", "A1 B2", "A1:A2", "A1 C1", "A1 A3", "A1:C1", "B1"].map(numbers)).count == 8)
    }

    @Test func addressesAreCountedTwice() {
        let formulas = [
            ("A1+$B$2*C$3-$D4", 4), ("SUM(A1:B2,'My ''A1'' sheet'!C3)", 3), ("\"A1\"&A1&\"say \"\"B2\"\"\"", 1),
            ("SUM(A:C)+SUM($1:3)", 4), ("LOG10(5)+ATAN2(A1,2)", 1), ("Sheet1!A1+Q1!B2", 2), ("XFE1+A1048577+ABCD1", 0),
            ("1E5+2.5+A1", 1), ("Rate+TRUE+A_1+a1", 1), ("#REF!+#N/A+#DIV/0!", 0), ("", 0), ("A1:B2:C3", 3),
        ]
        for (formula, count) in formulas {
            #expect(FormulaTemplate.countAddresses(Array(formula.utf8)) == count, "\(formula)")
            #expect(FormulaTemplate(formula) != nil, "\(formula)")
        }
        for formula in [
            "RAND()>0.5", "_xlfn.RANDARRAY(2)", "randbetween(1,2)", "[1]Sheet1!A1", "Table1[Column]", "\"open",
            "A1+'open",
        ] {
            #expect(FormulaTemplate(formula) == nil, "\(formula)")
        }
    }
}

// MARK: - speed

/// `XLOPT_L2_BENCH` in a release build. Rows copied one by one, each with its own copies of the rules, as in the
/// worst sheet of the corpus: 8 700 rules.
@Suite struct L2FormatSpeedTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["XLOPT_L2_BENCH"] != nil))
    func manyRules() throws {
        let clock = ContinuousClock()
        for (name, perRow, tall) in [("two rules a row", 2, 1), ("ten rules a row", 10, 1), ("tall ranges", 2, 100)] {
            let rows = 8_700 / perRow
            var old: [String] = []
            for row in 1...rows {
                for index in 0..<perRow {
                    old.append(
                        block(
                            "A\(row):Z\(row + tall - 1)",
                            rule("A\(row)&gt;$B$\(index + 1)", (row - 1) * perRow + index + 1)))
                }
            }
            let new = (0..<perRow).map { index in
                block("A1:Z\(rows + tall - 1)", rule("A1&gt;$B$\(index + 1)", index + 1))
            }
            var found: [L2Difference] = []
            let time = try clock.measure { found = try compare(old, tall == 1 ? new : old) }
            print("L2 format bench: \(name), \(old.count) rules, \(time)")
            #expect(found == [])
        }
    }
}
