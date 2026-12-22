import Foundation
import Testing
import XLCore
import XLPackage

@testable import XLModules

private typealias Outcome = ConditionalRuleKey.Outcome

private let maker = ConditionalRuleKeyMaker(
    formats: DifferentialFormats(contents: ["<a></>", "<a></>", "<b></>", nil, nil]))

private func areas(_ text: String) throws -> [CellArea] { try #require(SheetRangeText.areas(text)) }

private func outcome(
    _ formulas: [String] = [], at sqref: String = "A1", type: String = "expression",
    _ attributes: KeyValuePairs<String, String> = [:], children: String = "", isPivot: Bool = false,
    blockExtension: Bool = false, ruleExtension: Bool = false, pivots: Set<Int>? = []
) throws -> Outcome {
    let rule = ConditionalRule(
        type: type, priority: 7, attributes: attributes.map { .init(name: $0.key, value: $0.value) },
        formulas: formulas, children: children, hasExtension: ruleExtension)
    let block = ConditionalBlock(
        areas: try areas(sqref), isPivot: isPivot, hasExtension: blockExtension, rules: [rule])
    return maker.outcome(of: rule, in: block, pivotPriorities: pivots)
}

private func key(_ formula: String, at sqref: String = "A1") throws -> ConditionalRuleKey {
    guard case .key(let key) = try outcome([formula], at: sqref) else {
        Issue.record("no key: \(formula)")
        throw CancellationError()
    }
    return key
}

@Suite struct ConditionalRuleFormulaTests {
    /// The same formula written for two base cells.
    @Test(arguments: [
        ("A1>5", "A1", "A4>5", "A4"),
        ("a1>5", "A1", "A4>5", "A4"),
        ("$A1+A$1+$A$1", "A1", "$A3+C$1+$A$1", "C3"),
        ("SUM(B2:C5)", "A1", "SUM(D3:E6)", "C2"),
        ("SUM(A:B)", "A1", "SUM(C:D)", "C9"),
        ("SUM($A:B)", "A1", "SUM($A:D)", "C9"),
        ("SUM(1:$9)", "A1", "SUM(3:$9)", "K3"),
        ("Sheet2!A1>0", "A1", "Sheet2!B2>0", "B2"),
        ("'My ''A1'' sheet'!A1:B2>0", "A1", "'My ''A1'' sheet'!B2:C3>0", "B2"),
        ("Rate*A1", "A1", "Rate*A2", "A2"),
        ("A1=\"A1 \"\"B2\"\"\"", "A1", "A2=\"A1 \"\"B2\"\"\"", "A2"),
        ("#REF!+A1", "A1", "#REF!+A2", "A2"),
        ("LOG10(A1)", "A1", "LOG10(A2)", "A2"),
        ("$A$1=1", "A1", "$A$1=1", "XFD1048576"),
        // the corner of the box around all ranges, B1, not the first range
        ("B1>0", "C4:C6 B1:B3", "B7>0", "B7:B9"),
    ])
    func equal(left: String, at: String, right: String, there: String) throws {
        #expect(try key(left, at: at) == key(right, at: there))
    }

    @Test(arguments: [
        ("A1>5", "A1", "A1>5", "A4"),
        ("A1>5", "A1", "A4>6", "A4"),
        ("A1>5", "A1", "A$4>5", "A4"),
        ("A1>5", "A1", "$A4>5", "A4"),
        ("$A$1", "A1", "A1", "A1"),
        ("A1", "A1", "B1", "A1"),
        ("A1", "A1", "A2", "A1"),
        ("A1:B2", "A1", "A1,B2", "A1"),
        ("A1 B2", "A1", "A1,B2", "A1"),
        ("SUM(A:A)", "A1", "SUM($A:A)", "A1"),
        ("SUM(A:A)", "A1", "SUM(1:1)", "A1"),
        ("SUM(1:1)", "A1", "SUM(1:$1)", "A1"),
        ("SUM(A:A)", "A1", "SUM(A1:A1048576)", "A1"),
        ("Sheet2!A1", "A1", "Sheet3!A1", "A1"),
        ("Sheet2!A1", "A1", "A1", "A1"),
        ("'Sheet2'!A1", "A1", "'Sheet 2'!A1", "A1"),
        ("Rate", "A1", "Rate2", "A1"),
        ("\"A1\"", "A1", "\"A2\"", "A2"),  // text, not a reference
        ("\"x\"", "A1", "\"X\"", "A1"),
        ("'A1'!A1", "A1", "'A2'!A2", "A2"),  // a sheet called A1
        ("#REF!", "A1", "#N/A", "A1"),
        ("XFE1", "A1", "XFE2", "A2"),  // off the sheet: names
        // around the edge of the sheet: Excel sees one formula, a kept duplicate harms nobody
        ("XFD1", "A1", "A1", "B1"),
        ("A1048576", "A1", "A1", "A2"),
        // equal for Swift, not for Excel
        ("\"\u{e9}\"", "A1", "\"e\u{301}\"", "A1"),
    ])
    func different(left: String, at: String, right: String, there: String) throws {
        #expect(try key(left, at: at) != key(right, at: there))
    }

    @Test func numberAndOrderOfFormulas() throws {
        let both = try outcome(["1", "2"], type: "cellIs")
        #expect(try both == outcome(["1", "2"], type: "cellIs"))
        #expect(try both != outcome(["2", "1"], type: "cellIs"))
        #expect(try both != outcome(["12"], type: "cellIs"))
        #expect(try both != outcome(["1", "2", ""], type: "cellIs"))
    }

    @Test(arguments: [
        ("$A$1+Sheet2!$B$2+\"C3\"", false, false), ("$A1", true, false), ("A$1", false, true), ("A1", true, true),
        ("$A$1:A$1", false, true), ("$A:B", false, true), ("$1:2", true, false), ("$A:$B", false, false),
    ])
    func relativeAxes(formula: String, rows: Bool, columns: Bool) throws {
        let key = try key(formula)
        #expect(key.usesRelativeRows == rows && key.usesRelativeColumns == columns)
    }

    @Test(arguments: [
        "[1]Sheet1!A1", "'[1]My sheet'!A1", "'C:\\dir\\[Book.xlsx]S'!A1", "Table1[Total]", "[@Total]", "\"open",
        "A1='x",
        "A1?2", "$foo", "A$", "$A1(2)", "A01", "A1:B", "A :C", "1 :3", "1:", ":A1", "Table1[open",
    ])
    func unreadable(formula: String) throws {
        #expect(try outcome([formula]) == .refused(.unreadableFormula))
    }

    @Test(arguments: ["RAND()>A1", "randbetween(1,2)", "_xlfn.RANDARRAY(1)", "1+RAND ()", "[1]S!A1+RAND()"])
    func random(formula: String) throws {
        #expect(try outcome([formula]) == .refused(.randomFunction))
        #expect(try outcome(["[1]S!A1", formula], type: "cellIs") == .refused(.randomFunction))
    }

    @Test(arguments: ["\"RAND()\"", "BRAND(1)", "RAND!A1"])
    func notRandom(formula: String) throws { _ = try key(formula) }
}

@Suite struct ConditionalRuleShapeTests {
    @Test(arguments: ["stopIfTrue", "percent", "bottom", "equalAverage"])
    func falseByDefault(name: String) throws {
        let absent = try outcome()
        #expect(try outcome([name: "0"]) == absent && outcome([name: "false"]) == absent)
        #expect(try outcome([name: "1"]) != absent)
        #expect(try outcome([name: "1"]) == outcome([name: "true"]))
        #expect(try outcome([name: "maybe"]) != absent)
    }

    private func outcome(_ attributes: KeyValuePairs<String, String> = [:]) throws -> Outcome {
        try XLModulesTests.outcome(["A1"], attributes)
    }

    @Test func attributes() throws {
        #expect(try outcome(["aboveAverage": "1"]) == outcome())
        #expect(try outcome(["aboveAverage": "0"]) != outcome())
        #expect(try outcome(["operator": "equal", "text": "x"]) == outcome(["text": "x", "operator": "equal"]))
        #expect(try outcome(["operator": "equal"]) != outcome(["operator": "notEqual"]))
        #expect(try outcome(["text": "equal"]) != outcome(["operator": "equal"]))
        #expect(try outcome(["rank": "0"]) != outcome())
        #expect(try outcome() != XLModulesTests.outcome(["A1"], type: "cellIs"))
    }

    @Test func formatsByContent() throws {
        func format(_ id: String) throws -> Outcome { try outcome(["dxfId": id]) }
        #expect(try format("0") == format("1"))
        #expect(try format("0") != format("2"))
        #expect(try format("0") != outcome())
        // equal to itself only: a format nobody can read, a number outside the list
        #expect(try format("3") == format("3") && format("3") != format("4"))
        #expect(try format("9") == format("9") && format("9") != format("8") && format("9") != outcome())
    }

    @Test func classes() throws {
        for (type, expected) in [
            ("timePeriod", ConditionalRuleClass.cell), ("duplicateValues", .range), ("iconSet", .drawing),
        ] {
            guard case .key(let key) = try XLModulesTests.outcome(type: type) else {
                Issue.record("\(type)")
                continue
            }
            #expect(key.ruleClass == expected)
        }
        // copies are looked for by the caller among rules of equal keys: the cells are not in the key
        #expect(
            try XLModulesTests.outcome(at: "A1:A9", type: "duplicateValues")
                == XLModulesTests.outcome(at: "B1", type: "duplicateValues"))
        #expect(
            try XLModulesTests.outcome(type: "colorScale", children: "(a)")
                != XLModulesTests.outcome(type: "colorScale", children: "(b)"))
    }

    @Test func refusals() throws {
        #expect(try XLModulesTests.outcome(type: "") == .refused(.unknownType))
        #expect(try XLModulesTests.outcome(type: "Expression") == .refused(.unknownType))
        for type in ["expression", "duplicateValues"] {
            #expect(try XLModulesTests.outcome(type: type, isPivot: true) == .refused(.pivot))
            #expect(try XLModulesTests.outcome(type: type, pivots: [7]) == .refused(.pivot))
            #expect(try XLModulesTests.outcome(type: type, pivots: nil) == .refused(.pivot))
            #expect(try XLModulesTests.outcome(type: type, blockExtension: true) == .refused(.extension))
            #expect(try XLModulesTests.outcome(type: type, ruleExtension: true) == .refused(.extension))
        }
        let nowhere = ConditionalBlock(areas: [], isPivot: false, hasExtension: false)
        let rule = ConditionalRule(type: "expression", priority: 1, attributes: [], hasExtension: false)
        #expect(maker.outcome(of: rule, in: nowhere, pivotPriorities: []) == .refused(.unreadableFormula))
    }
}

// MARK: - against the reference

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private struct KeyedSheet {
    let part: String
    let hasProblem: Bool
    /// In document order.
    let rules: [(priority: Int, outcome: Outcome)]

    /// The priorities of the rules that repeat the key of an earlier one, by priority.
    var repeated: [Int] {
        var seen: Set<ConditionalRuleKey> = []
        let sorted = rules.enumerated().sorted { ($0.element.priority, $0.offset) < ($1.element.priority, $1.offset) }
        return sorted.compactMap { _, rule in
            guard case .key(let key) = rule.outcome else { return nil }
            return seen.insert(key).inserted ? nil : rule.priority
        }
    }

    var refusals: [ConditionalRuleKey.Refusal] {
        rules.compactMap { if case .refused(let refusal) = $0.outcome { refusal } else { nil } }
    }

    /// A number per rule, equal for equal keys, or the reason.
    var labels: [String] {
        var numbers: [ConditionalRuleKey: Int] = [:]
        return rules.map { rule in
            switch rule.outcome {
            case .refused(let refusal): return refusal.rawValue
            case .key(let key):
                let number = numbers[key] ?? numbers.count
                numbers[key] = number
                return String(number)
            }
        }
    }
}

/// The worksheets with rules; empty for `.xlsb`.
private func keyedSheets(_ url: URL) async throws -> [KeyedSheet] {
    let gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
    guard let context = gate.context, let package = gate.package else { return [] }
    let sheets = context.sheets.entries.filter {
        $0.kind == .worksheet && $0.part?.rawValue.hasSuffix(".xml") == true
    }
    guard !sheets.isEmpty else { return [] }
    let styles = try await RangeStyles.load(from: package, context: context)
    let maker = ConditionalRuleKeyMaker(formats: styles.formats)
    var result: [KeyedSheet] = []
    for part in sheets.compactMap(\.part) {
        let formats = try await SheetScanner.scan(part, of: package, context: context).formats
        guard formats.ruleCount > 0 else { continue }
        let keep = try await KeepAreas.load(sheet: part, from: package, context: context)
        let pivots = keep.pivotPrioritiesUnknown ? nil : keep.pivotPriorities
        let rules = formats.blocks.flatMap { block in
            block.rules.map { ($0.priority, maker.outcome(of: $0, in: block, pivotPriorities: pivots)) }
        }
        result.append(KeyedSheet(part: part.rawValue, hasProblem: formats.problem != nil, rules: rules))
    }
    return result
}

@Suite struct ConditionalRuleKeyFixtureTests {
    /// What the reference removed, or kept in spite of an equal rule, is exactly what repeats a key.
    @Test func repeatedRules() async throws {
        var compared = 0
        for (file, expected) in try expectations("RANGE-003") where file != "neg_alternate_content.xlsx" {
            guard let sheet = expected["sheet"] else { continue }
            let rows = (sheet["removed"]?.array ?? []) + (sheet["kept"]?.array ?? [])
            let keyed = try await keyedSheets(Fixtures.url("RANGE-003/\(file)"))
            #expect(keyed.count == 1 && !keyed.contains { $0.hasProblem }, "\(file)")
            #expect(keyed.first?.repeated == rows.compactMap { $0.array?.first?.int }.sorted(), "\(file)")
            compared += 1
        }
        #expect(compared >= 26)
    }

    @Test(arguments: [
        ("neg_pivot.xlsx", ConditionalRuleKey.Refusal.pivot), ("neg_random.xlsx", .randomFunction),
        ("neg_unreadable_formula.xlsx", .unreadableFormula), ("neg_data_bar_pair.xlsx", .extension),
    ])
    func refused(file: String, reason: ConditionalRuleKey.Refusal) async throws {
        let sheet = try #require(try await keyedSheets(Fixtures.url("RANGE-003/\(file)")).first)
        #expect(!sheet.refusals.isEmpty && sheet.refusals.allSatisfy { $0 == reason })
    }
}

// MARK: - the corpus run

// XLOPT_RULES_LIST: one book per line, "corpus<TAB>absolute path<TAB>name" (private names are cNNN only).
// XLOPT_RULES_OUT: a JSON Lines file, one row per book: part names, reasons and group numbers, never content.
private let environment = ProcessInfo.processInfo.environment

@Suite struct ConditionalRuleKeyCorpusTests {
    @Test(.enabled(if: environment["XLOPT_RULES_LIST"] != nil && environment["XLOPT_RULES_OUT"] != nil))
    func groups() async throws {
        let list = try #require(environment["XLOPT_RULES_LIST"])
        let out = try #require(environment["XLOPT_RULES_OUT"])
        var rows = Data()
        for line in try String(contentsOf: URL(filePath: list), encoding: .utf8).split(separator: "\n") {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 3 else { continue }
            var row: [String: Any] = ["name": fields[2]]
            do {
                row["sheets"] = try await keyedSheets(URL(filePath: fields[1])).map {
                    ["part": $0.part, "problem": $0.hasProblem, "labels": $0.labels] as [String: Any]
                }
            } catch {
                row["error"] = "\(type(of: error))"
            }
            rows.append(try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]))
            rows.append(UInt8(ascii: "\n"))
        }
        try rows.write(to: URL(filePath: out))
    }
}
