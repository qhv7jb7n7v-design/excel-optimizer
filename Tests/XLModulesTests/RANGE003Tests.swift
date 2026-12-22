import Crypto
import Foundation
import Testing
import XLCore
import XLPackage

@testable import XLModules

private func areas(_ text: String) throws -> [CellArea] { try #require(SheetRangeText.areas(text)) }

private struct Cell: Hashable {
    let row, column: Int
}

private func cells(_ areas: [CellArea]) -> Set<Cell> {
    var result: Set<Cell> = []
    for area in areas {
        for row in area.firstRow...area.lastRow {
            for column in area.firstColumn...area.lastColumn { result.insert(Cell(row: row, column: column)) }
        }
    }
    return result
}

/// SplitMix64: the same numbers on every run.
private struct Numbers: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }

    mutating func area(rows: Int, columns: Int) -> CellArea {
        let row = Int.random(in: 1...rows, using: &self)
        let column = Int.random(in: 1...columns, using: &self)
        return CellArea(
            firstRow: row, firstColumn: column, lastRow: Int.random(in: row...min(rows, row + 4), using: &self),
            lastColumn: Int.random(in: column...min(columns, column + 2), using: &self))
    }
}

// MARK: - cells

@Suite struct CellSetTests {
    /// Grown ranges hold exactly the old cells and the new ones, and what is added never overlaps.
    @Test func unionHoldsTheSameCells() throws {
        var numbers = Numbers(state: 1)
        for _ in 0..<300 {
            var work = WorkBudget(1_000_000)
            var set = CellSet([numbers.area(rows: 16, columns: 6)])
            var expected = cells(set.areas)
            for _ in 0..<8 {
                // apart from each other, as the ranges of one rule usually are
                let first = numbers.area(rows: 16, columns: 6)
                let more = [first] + numbers.area(rows: 16, columns: 6).subtracting(first)
                for area in try set.missing(from: more, &work) { set.add(area) }
                expected.formUnion(cells(more))
                #expect(cells(set.areas) == expected)
                #expect(set.areas.reduce(0) { $0 + cells([$1]).count } == expected.count)
                #expect(set.count == set.areas.count)
                #expect(set.firstRow == expected.map(\.row).min() && set.firstColumn == expected.map(\.column).min())
                #expect(try set.missing(from: more, &work).isEmpty)
            }
        }
    }

    /// The same cells cut in another way give the same list, other cells another one.
    @Test func canonicalForm() throws {
        var numbers = Numbers(state: 2)
        var byCells: [Set<Cell>: [CellArea]] = [:]
        var forms: Set<[CellArea]> = []
        for _ in 0..<2_000 {
            var work = WorkBudget(1_000_000)
            let list = (0..<3).map { _ in numbers.area(rows: 3, columns: 3) }
            let form = try CellSet.canonical(list, &work)
            #expect(cells(form) == cells(list))
            #expect(byCells[cells(list), default: form] == form)
            byCells[cells(list)] = form
            forms.insert(form)
        }
        #expect(forms.count == byCells.count && forms.count > 50)
    }

    @Test func indexFindsWhatOverlaps() throws {
        var numbers = Numbers(state: 3)
        var index = AreaIndex<Int>()
        var all: [CellArea] = [CellArea(firstRow: 1, firstColumn: 1, lastRow: 1_048_576, lastColumn: 1)]
        all += (0..<200).map { _ in
            let row = Int.random(in: 1...1_000_000, using: &numbers)
            let height = 1 << Int.random(in: 0...16, using: &numbers)
            let column = Int.random(in: 1...20, using: &numbers)
            return CellArea(
                firstRow: row, firstColumn: column, lastRow: min(1_048_576, row + height), lastColumn: column + 1)
        }
        for (number, area) in all.enumerated() { index.insert(area, number) }
        for query in all {
            var work = WorkBudget(1_000_000)
            var found: Set<Int> = []
            _ = try index.contains(sharing: query, &work) { _, number, _ in
                found.insert(number)
                return false
            }
            #expect(found == Set(all.indices.filter { all[$0].intersects(query) }))
        }
    }

    @Test(arguments: ["A1", "B2:C9", "A1:A1048576", "A3:XFD5", "XFD1048576", "Z1:AA2", "ZZ7:AAA7"])
    func references(text: String) throws {
        #expect(try areas(text).map(\.reference) == [text])
    }
}

// MARK: - rules

/// A sheet of rules, each block with one: kinds differ in their formula, one of them looks at its own cell.
private struct SmallSheet {
    struct Item {
        let areas: [CellArea]
        let kind: Int
        let priority: Int
    }

    static let relativeKind = 3

    var items: [Item]
    var extended: [ExtendedRule] = []

    static func random(_ numbers: inout Numbers) -> SmallSheet {
        // a few priorities repeat
        var items = (1...12).map { number in
            Item(
                areas: (0..<Int.random(in: 1...2, using: &numbers)).map { _ in numbers.area(rows: 12, columns: 4) },
                kind: Int.random(in: 0...relativeKind, using: &numbers),
                priority: Int.random(in: 0...9, using: &numbers) == 0 ? 5 : number * 2)
        }
        items.shuffle(using: &numbers)
        var sheet = SmallSheet(items: items)
        if Bool.random(using: &numbers) {
            sheet.extended = [
                ExtendedRule(id: nil, priority: 9, areas: [numbers.area(rows: 12, columns: 4)])
            ]
        }
        return sheet
    }

    var formats: SheetFormats {
        var formats = SheetFormats()
        formats.blocks = items.map { item in
            var block = ConditionalBlock(areas: item.areas, isPivot: false, hasExtension: false)
            let base = block.base.map {
                CellArea(firstRow: $0.row, firstColumn: $0.column, lastRow: $0.row, lastColumn: $0.column).reference
            }
            let formula = item.kind == Self.relativeKind ? "\(base ?? "")>0" : "$Z$\(item.kind + 1)>0"
            block.rules = [
                ConditionalRule(
                    type: "expression", priority: item.priority, attributes: [], formulas: [formula],
                    hasExtension: false)
            ]
            return block
        }
        formats.extended = extended
        return formats
    }

    /// What the cell shows, in order, repeats struck out. `moved`: where a base cell went from its place.
    func view(_ cell: Cell, _ areas: [Int: [CellArea]]) -> [[Int]] {
        var rules: [(priority: Int, number: Int, seen: [Int])] = []
        for (number, item) in items.enumerated() {
            guard let now = areas[number], covers(now, cell) else { continue }
            var seen = [item.kind]
            if item.kind == Self.relativeKind {
                func corner(_ list: [CellArea]) -> (Int, Int) {
                    (list.map(\.firstRow).min() ?? 0, list.map(\.firstColumn).min() ?? 0)
                }
                let (was, new) = (corner(item.areas), corner(now))
                seen += [was.0 - new.0, was.1 - new.1]
            }
            rules.append((item.priority, number, seen))
        }
        for (number, rule) in extended.enumerated() where covers(rule.areas ?? [], cell) {
            rules.append((rule.priority ?? 0, 1_000 + number, [100 + number]))
        }
        var view: [[Int]] = []
        for rule in rules.sorted(by: { ($0.priority, $0.number) < ($1.priority, $1.number) })
        where !view.contains(rule.seen) { view.append(rule.seen) }
        return view
    }

    private func covers(_ areas: [CellArea], _ cell: Cell) -> Bool {
        areas.contains {
            $0.firstRow <= cell.row && cell.row <= $0.lastRow && $0.firstColumn <= cell.column
                && cell.column <= $0.lastColumn
        }
    }
}

private func plan(
    _ formats: SheetFormats, pivots: Set<Int>? = [], workLimit: Int = RuleMerger.workLimit
) throws -> RuleMergePlan {
    let maker = ConditionalRuleKeyMaker(formats: DifferentialFormats(contents: []))
    let outcomes = formats.blocks.map { block in
        block.rules.map { maker.outcome(of: $0, in: block, pivotPriorities: pivots) }
    }
    return try RuleMerger.plan(formats, outcomes, workLimit: workLimit)
}

/// The ranges of every rule that is left, by its number; the edits say so, or the source.
private func ranges(_ formats: SheetFormats, _ plan: RuleMergePlan) throws -> [Int: [CellArea]] {
    let edits = Dictionary(uniqueKeysWithValues: plan.edits.map { ($0.block, $0) })
    var result: [Int: [CellArea]] = [:]
    var first = 0
    for (index, block) in formats.blocks.enumerated() {
        if let edit = edits[index] {
            #expect(edit.rules == block.rules.count)
            for group in edit.groups {
                for rule in group.rules { result[first + rule] = try areas(group.sqref) }
            }
            #expect(edit.groups.flatMap(\.rules) == edit.groups.flatMap(\.rules).sorted())
        } else {
            for rule in block.rules.indices { result[first + rule] = block.areas }
        }
        first += block.rules.count
    }
    return result
}

@Suite struct RuleMergerTests {
    /// The property RANGE-003 stands on, on small sheets where every cell can be asked.
    @Test func everyCellShowsTheSame() throws {
        var numbers = Numbers(state: 4)
        var merged: [RuleMerge: Int] = [:]
        var kept: [KeptRuleReason: Int] = [:]
        for _ in 0..<400 {
            let sheet = SmallSheet.random(&numbers)
            let formats = sheet.formats
            let plan = try plan(formats)
            let before = Dictionary(
                uniqueKeysWithValues: sheet.items.enumerated().map { ($0.offset, $0.element.areas) })
            let after = try ranges(formats, plan)
            #expect(after.count == plan.rulesAfter)
            #expect(plan.areas(in: formats) == after.sorted { $0.key < $1.key }.map(\.value))
            for row in 1...12 {
                for column in 1...4 {
                    let cell = Cell(row: row, column: column)
                    #expect(sheet.view(cell, before) == sheet.view(cell, after))
                }
            }
            for item in plan.merged { merged[item.how, default: 0] += 1 }
            for item in plan.kept { kept[item.reason, default: 0] += 1 }
        }
        // the sheets are not too tame
        #expect(min(merged[.covered] ?? 0, merged[.extended] ?? 0) > 20)
        #expect(min(kept[.ruleBetween] ?? 0, kept[.baseCellMoves] ?? 0) > 20)
    }

    /// Where a rule stands in the sheet does not matter, only its priority.
    @Test func orderInTheDocument() throws {
        var numbers = Numbers(state: 5)
        for _ in 0..<50 {
            var sheet = SmallSheet.random(&numbers)
            sheet.items = sheet.items.enumerated().map {
                .init(areas: $0.element.areas, kind: $0.element.kind, priority: $0.offset * 3 + 1)
            }
            func decisions(_ sheet: SmallSheet) throws -> [[Int]] {
                let formats = sheet.formats
                let plan = try plan(formats)
                #expect(try plan == XLModulesTests.plan(formats))
                return plan.merged.map { [sheet.items[$0.rule].priority, sheet.items[$0.survivor].priority] }
            }
            let expected = try decisions(sheet)
            sheet.items.shuffle(using: &numbers)
            #expect(try decisions(sheet) == expected)
        }
    }

    private func sheet(_ rules: [(sqref: String, priority: Int)], type: String = "expression") throws -> SheetFormats {
        var formats = SheetFormats()
        formats.blocks = try rules.map { rule in
            ConditionalBlock(
                areas: try areas(rule.sqref), isPivot: false, hasExtension: false,
                rules: [
                    ConditionalRule(
                        type: type, priority: rule.priority, attributes: [],
                        formulas: type == "expression" ? ["$Z$1"] : [], hasExtension: false)
                ])
        }
        return formats
    }

    @Test func copiesOfRulesThatLookAtTheirRange() throws {
        let formats = try sheet(
            [("A1:A4", 1), ("A3:A4 A1:A2", 2), ("A1:A5", 3), ("A1:A5", 4)], type: "duplicateValues")
        let plan = try plan(formats)
        #expect(
            plan.merged == [
                .init(rule: 1, survivor: 0, how: .exactCopy), .init(rule: 3, survivor: 2, how: .exactCopy),
            ])
        #expect(plan.kept == [.init(rule: 2, reason: .wholeRangeRule)])
        #expect(plan.edits.map(\.block) == [1, 3] && plan.edits.allSatisfy { $0.groups.isEmpty })
    }

    /// A rule that is never compared stands in the way all the same.
    @Test func refusedRulesAreObstacles() throws {
        var formats = try sheet([("A1", 1), ("A2:A3", 2), ("A2", 3)])
        #expect(try plan(formats).merged.count == 2)
        #expect(try plan(formats, pivots: [2]).kept.map(\.reason) == [.pivot, .ruleBetween])
        formats.extended = [ExtendedRule(id: "x", priority: nil, areas: nil)]
        #expect(try plan(formats).merged.map(\.how) == [.covered])
        // the other half of a pair has the priority of the main rule
        formats.blocks[0].rules[0].extensionIDs = ["x"]
        #expect(try plan(formats).merged.count == 2)
    }

    /// Rules of one element keep their order when it is split.
    @Test func splitKeepsTheOrder() throws {
        var formats = try sheet([("A1", 1), ("A2", 5)])
        for (number, formula) in ["$Z$2", "$Z$1", "$Z$3"].enumerated() {
            formats.blocks[0].rules.append(
                ConditionalRule(
                    type: "expression", priority: number + 2, attributes: [], formulas: [formula], hasExtension: false))
        }
        let edits = try plan(formats).edits
        #expect(edits.map(\.block) == [0, 1])
        // rule 2 repeats rule 0 on its own cell and goes
        #expect(
            edits.first?.groups == [
                FormatGroup(sqref: "A1:A2", rules: [0]), FormatGroup(sqref: "A1", rules: [1, 3]),
            ])
    }

    @Test func nothingIsPlannedForASheetWithAProblem() throws {
        var formats = try sheet([("A1", 1), ("A2", 2)])
        formats.problem = .unexpectedMarkup
        #expect(try plan(formats) == RuleMergePlan(rulesBefore: 2))
    }

    /// 8 711 rules: the longest list of the corpora. The bound is on the work, which a busy machine does not change.
    @Test func longListsAreNotComparedInPairs() throws {
        let rows = try sheet((0..<8_711).map { ("B\($0 * 2 + 1):D\($0 * 2 + 1)", $0 + 1) })
        let plan = try plan(rows, workLimit: 3_000_000)
        #expect(plan.merged.count == 8_709 && plan.kept.map(\.reason) == [.tooManyRanges])
        #expect(throws: WorkBudget.Exceeded.self) { try XLModulesTests.plan(rows, workLimit: 1_000) }
    }
}

// MARK: - names

@Suite struct RandomNamesTests {
    private func names(_ definitions: String, sheets: SheetDirectory) throws -> WorkbookNames {
        let text =
            "<workbook xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><definedNames>"
            + definitions + "</definedNames></workbook>"
        return try WorkbookNames.read(MemoryByteSource(Array(text.utf8)), sheets: sheets, limits: ReadLimits())
    }

    private static let definitions = [
        ("Limit", "Sheet1!$A$1"), ("Dice", "RAND()*6"), ("Throw", "Dice+1"), ("Odd", "=_xlfn.RANDARRAY(2)"),
        ("Loop", "Back+1"), ("Back", "Loop"), ("Lost", "Nobody+1"), ("Text", "\"RAND()\""), ("Broken", "\"open"),
        ("Draw", "_xlfn.LAMBDA(1+RANDBETWEEN(1,2))"), ("Far", "[1]!Dice"), ("Deep", "Limit*Limit"),
    ].map { "<definedName name=\"\($0.0)\">\($0.1)</definedName>" }.joined()

    @Test(
        arguments: [
            ("A1>5", nil), ("Limit>A1", nil), ("limit>A1", nil), ("Deep>1", nil), ("Text=1", nil), ("SUM(A1)", nil),
            ("MyFunction(A1)", nil), ("Dice>3", .randomFunction), ("Throw>3", .randomFunction),
            ("Odd", .randomFunction),
            ("Draw()", .randomFunction), ("Loop", .unreadableFormula), ("Lost", .unreadableFormula),
            ("Nobody", .unreadableFormula), ("Broken", .unreadableFormula), ("Far", .unreadableFormula),
            ("Sheet1!Limit", .unreadableFormula), ("Lost+Dice", .randomFunction),
            ("Local", .randomFunction), ("Twice", .unreadableFormula),
        ] as [(String, ConditionalRuleKey.Refusal?)])
    func refusals(formula: String, expected: ConditionalRuleKey.Refusal?) throws {
        let more =
            "<definedName name=\"Local\" localSheetId=\"0\">RAND()</definedName>"
            + "<definedName name=\"Local\">1</definedName><definedName name=\"Twice\">1</definedName>"
            + "<definedName name=\"Twice\">1</definedName>"
        let names = try names(
            Self.definitions + more, sheets: SheetDirectory(source: .workbookXML, orderKnown: true, entries: []))
        var random = RandomNames(names: names, localSheetId: 0)
        #expect(random.refusal(of: [formula]) == expected)
        #expect(random.refusal(of: ["A1", formula]) == expected)
    }

    @Test func unknownSheetNumber() throws {
        let names = try names(
            Self.definitions, sheets: SheetDirectory(source: .workbookXML, orderKnown: false, entries: []))
        var random = RandomNames(names: names, localSheetId: nil)
        #expect(random.refusal(of: ["Limit"]) == .unreadableFormula)
        #expect(random.refusal(of: ["SUM(A1)"]) == nil)
    }

    @Test func longChains() throws {
        let chain = (0..<5_000).map { "<definedName name=\"n_\($0)\">n_\($0 + 1)</definedName>" }.joined()
        let names = try names(chain, sheets: SheetDirectory(source: .workbookXML, orderKnown: true, entries: []))
        var random = RandomNames(names: names, localSheetId: 0)
        #expect(random.refusal(of: ["n_0"]) == .unreadableFormula)
    }
}

// MARK: - fixtures against the reference

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private func opened(_ url: URL) async -> (package: any ReadOnlyPackage, context: AnalysisContext)? {
    let gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
    guard let context = gate.context, let package = gate.package else { return nil }
    return (package, context)
}

@Suite struct RANGE003FixtureTests {
    private static let neverCompared: Set<KeptRuleReason> = [
        .pivot, .extension, .randomFunction, .unreadableFormula, .unknownType,
    ]

    @Test func decisions() async throws {
        var compared = 0
        for (file, expected) in try expectations("RANGE-003") {
            let (package, context) = try #require(await opened(Fixtures.url("RANGE-003/\(file)")))
            let output = try await RuleMergeOptimizer().propose(package, context: context)
            #expect(output.findings.isEmpty)
            #expect((output.opportunities.count == 1) == expected["offered"]?.bool, "\(file)")
            compared += 1
            guard let wanted = expected["sheet"] else { continue }

            let sheets = try await RuleMergeOptimizer.sheets(package, context)
            guard let sheet = sheets.first else {
                // markup in an unexpected place, or a single rule
                #expect(wanted["removed"]?.array?.isEmpty == true, "\(file)")
                #expect(
                    wanted["kept"]?.array?.allSatisfy { $0.array?.last?.string == "unexpectedMarkup" } == true,
                    "\(file)")
                continue
            }
            let priorities = sheet.formats.blocks.flatMap { $0.rules.map(\.priority) }
            let removed = sheet.plan.merged.map { item -> JSONValue in
                .array([
                    .number(priorities[item.rule]), .number(priorities[item.survivor]), .string(item.how.rawValue),
                ])
            }
            #expect(removed == wanted["removed"]?.array, "\(file)")
            let kept = sheet.plan.kept.filter { !Self.neverCompared.contains($0.reason) }.map { item -> JSONValue in
                .array([.number(priorities[item.rule]), .string(item.reason.rawValue)])
            }
            #expect(kept == wanted["kept"]?.array, "\(file)")

            let after = try ranges(sheet.formats, sheet.plan)
            // the same cells; how they are cut into ranges is free (RANGE-003, 2.4)
            var changed: [String: [CellArea]] = [:]
            var work = WorkBudget(1_000_000)
            let before = sheet.formats.blocks.flatMap { block in block.rules.map { _ in block.areas } }
            for (rule, areas) in after where areas != before[rule] {
                changed[String(priorities[rule])] = try CellSet.canonical(areas, &work)
            }
            let texts = try #require(wanted["sqref"]?.object)
            #expect(
                try changed == texts.mapValues { try CellSet.canonical(areas(#require($0.string)), &work) }, "\(file)")
        }
        #expect(compared == 30)
    }

    /// A sheet L2 could not check, or one that takes too long, is not offered, and the user is told why.
    @Test(
        arguments: [
            (RuleMergeOptimizer.Limits(pairs: 13), nil), (.init(pairs: 12), .tooManyZones),
            (.init(work: 1), .tooManyComparisons),
        ] as [(RuleMergeOptimizer.Limits, RuleMergeOptimizer.LimitReason?)])
    func limits(limits: RuleMergeOptimizer.Limits, reason: RuleMergeOptimizer.LimitReason?) async throws {
        let (package, context) = try #require(await opened(Fixtures.url("RANGE-003/pos_covered.xlsx")))
        // rules 1 and 2 on B1:B10, rule 3 on B3:B4: 2, 3 and 2 pairs before, three times 2 after
        let output = try await RuleMergeOptimizer(limits: limits).propose(package, context: context)
        #expect(output.opportunities.count == (reason == nil ? 1 : 0))
        #expect(output.findings.map(\.code.rawValue) == (reason == nil ? [] : ["RANGE-003.limitExceeded"]))
        guard let reason else { return }
        let finding = try #require(output.findings.first)
        #expect(finding.severity == .warning && finding.subjects.count == 1)
        #expect(finding.message.arguments.last == .literal(reason.rawValue))
    }

    /// Nothing to merge: the limit of L2 does not matter.
    @Test func limitWithoutDuplicates() async throws {
        let (package, context) = try #require(await opened(Fixtures.url("RANGE-003/neg_differences.xlsx")))
        let output = try await RuleMergeOptimizer(limits: .init(pairs: 0)).propose(package, context: context)
        #expect(output.opportunities.isEmpty && output.findings.isEmpty)
    }

    @Test func opportunity() async throws {
        let (package, context) = try #require(await opened(Fixtures.url("RANGE-003/pos_split_block.xlsx")))
        let output = try await RuleMergeOptimizer().propose(package, context: context)
        let opportunity = try #require(output.opportunities.first)
        #expect(opportunity.id.rawValue == "RANGE-003" && opportunity.risk == .medium && opportunity.benefit == .tidy)
        #expect(opportunity.confirmations == [.conditionalFormatMerge] && !opportunity.selectedByDefault)
        #expect(opportunity.changeSet.changes.count == 1)
        guard case .editSheet(let edit) = opportunity.changeSet.changes.first?.action else {
            Issue.record("no sheet edit")
            return
        }
        #expect(
            edit
                == SheetEdit(formats: [
                    FormatBlockEdit(
                        block: 0, rules: 2,
                        groups: [
                            FormatGroup(sqref: "A1:A9", rules: [0]), FormatGroup(sqref: "A1:A5", rules: [1]),
                        ]),
                    FormatBlockEdit(block: 1, rules: 1, groups: []),
                ]))
        let declined = RuleMergeOptimizer(declined: [.conditionalFormatMerge])
        #expect(try await declined.propose(package, context: context).opportunities.isEmpty)
    }

    /// Together with the other operations, in any order, the plan is the same.
    @Test func planDoesNotDependOnTheOrder() async throws {
        let (package, context) = try #require(await opened(Fixtures.url("RANGE-003/pos_copied_rows.xlsx")))
        var opportunities: [OptimizationOpportunity] = []
        for optimizer in ModuleCatalog.optimizers02 + [RuleMergeOptimizer()] {
            opportunities += try await optimizer.propose(package, context: context).opportunities
        }
        let selection = Set(opportunities.map(\.id))
        #expect(selection.count >= 2)
        let expected = try Planner(policy: context.policy, opportunities: opportunities).plan(selection: selection)
        #expect(expected.requiredConfirmations.contains(.conditionalFormatMerge))
        for _ in 0..<opportunities.count {
            opportunities.append(opportunities.removeFirst())
            #expect(
                try Planner(policy: context.policy, opportunities: opportunities).plan(selection: selection) == expected
            )
        }
    }
}

// MARK: - the corpus run

// XLOPT_MERGE_LIST: one book per line, "corpus<TAB>absolute path<TAB>name" (private names are cNNN only).
// XLOPT_MERGE_OUT: a JSON Lines file, one row per book: part names, reasons, counts and digests, never content.
private let environment = ProcessInfo.processInfo.environment

private func digest(_ lines: [String]) -> String {
    SHA256.hash(data: Data(lines.joined(separator: "\n").utf8))
        .map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
}

private func row(_ sheet: RuleMergeOptimizer.Sheet) throws -> [String: Any] {
    let after = try ranges(sheet.formats, sheet.plan)
    var numbers: [Int] = []
    var first = 0
    let edited = Set(sheet.plan.edits.map(\.block))
    for (index, block) in sheet.formats.blocks.enumerated() {
        if edited.contains(index) { numbers += first..<(first + block.rules.count) }
        first += block.rules.count
    }
    let lines = numbers.compactMap { rule in
        after[rule].map { "\(rule) " + $0.map(\.reference).joined(separator: " ") }
    }
    return [
        "part": sheet.part.rawValue, "rules": sheet.plan.rulesBefore,
        "merged": digest(sheet.plan.merged.map { "\($0.rule) \($0.survivor) \($0.how.rawValue)" }),
        "kept": digest(
            sheet.plan.kept.filter {
                [.ruleBetween, .baseCellMoves, .tooManyRanges, .wholeRangeRule].contains($0.reason)
            }
            .map { "\($0.rule) \($0.reason.rawValue)" }),
        "ranges": digest(lines), "how": sheet.plan.merged.map(\.how.rawValue),
        "why": sheet.plan.kept.map(\.reason.rawValue),
        "pairs": sheet.pairs(limit: .max), "limit": sheet.limit?.rawValue ?? "",
        "groups": sheet.plan.edits.reduce(0) { $0 + max(0, $1.groups.count - 1) },
    ]
}

@Suite struct RANGE003CorpusTests {
    @Test(.enabled(if: environment["XLOPT_MERGE_LIST"] != nil && environment["XLOPT_MERGE_OUT"] != nil))
    func decisions() async throws {
        let list = try #require(environment["XLOPT_MERGE_LIST"])
        let out = try #require(environment["XLOPT_MERGE_OUT"])
        var rows = Data()
        for line in try String(contentsOf: URL(filePath: list), encoding: .utf8).split(separator: "\n") {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 3 else { continue }
            var book: [String: Any] = ["name": fields[2]]
            if let (package, context) = await opened(URL(filePath: fields[1])), context.format.kind != .xlsb {
                // the reference knows nothing of names
                book["plain"] = try await RuleMergeOptimizer.sheets(package, context, checksNames: false).map(row)
                // everything is read by now: what is left is the keys and the decisions of the whole workbook
                let start = ContinuousClock.now
                let sheets = try await RuleMergeOptimizer.sheets(package, context)
                book["milliseconds"] = (ContinuousClock.now - start) / .milliseconds(1)
                book["named"] = try sheets.map(row)
                book["offered"] = try await RuleMergeOptimizer().propose(package, context: context).opportunities.count
            }
            rows.append(try JSONSerialization.data(withJSONObject: book, options: [.sortedKeys]))
            rows.append(UInt8(ascii: "\n"))
        }
        try rows.write(to: URL(filePath: out))
    }
}
