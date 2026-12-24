import Crypto
import Foundation
import Testing
import XLPackage

@testable import XLCore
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
                for area in try set.missing(from: more, &work) { try set.add(area, &work) }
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
        /// 0 and 1 have the same content.
        var format = 0
        var stops = false
        /// `extLst`: never compared.
        var isForeign = false
    }

    static let formats = DifferentialFormats(contents: ["red", "red", "bold"])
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

    /// Fewer kinds, and rules that differ in the format, in `stopIfTrue`, in an extension; some stand there twice.
    static func withRepeats(_ numbers: inout Numbers) -> SmallSheet {
        var sheet = random(&numbers)
        sheet.items = sheet.items.map { item in
            Item(
                areas: item.areas, kind: item.kind % 2 == 0 ? 0 : relativeKind, priority: item.priority,
                format: [0, 0, 1, 1, 2].randomElement(using: &numbers) ?? 0,
                stops: Int.random(in: 0...5, using: &numbers) == 0,
                isForeign: Int.random(in: 0...9, using: &numbers) == 0)
        }
        for _ in 0..<3 { sheet.items.append(sheet.items[Int.random(in: 0..<12, using: &numbers)]) }
        return sheet
    }

    /// The sheet as the plan leaves it.
    func after(_ areas: [Int: [CellArea]]) -> SmallSheet {
        var sheet = self
        sheet.items = areas.sorted { $0.key < $1.key }.map { number, areas in
            let item = items[number]
            return Item(
                areas: areas, kind: item.kind, priority: item.priority, format: item.format, stops: item.stops,
                isForeign: item.isForeign)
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
                    type: "expression", priority: item.priority,
                    attributes: [.init(name: "dxfId", value: "\(item.format)")]
                        + (item.stops ? [.init(name: "stopIfTrue", value: "1")] : []),
                    formulas: [formula], hasExtension: item.isForeign)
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
            var seen = [item.kind, item.format / 2, item.stops ? 1 : 0, item.isForeign ? number + 1 : 0]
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
    let maker = ConditionalRuleKeyMaker(formats: SmallSheet.formats)
    let outcomes = formats.blocks.map { block in
        block.rules.map { maker.outcome(of: $0, in: block, pivotPriorities: pivots) }
    }
    var work = WorkBudget(workLimit)
    return try RuleMerger.plan(formats, outcomes, &work)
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

    /// One pass joins what a second one would: a repeat of the same rule is not in the way (RANGE-003, 2.4). What is
    /// left is a rule that goes itself, later, and had the priority of another.
    @Test func aSecondPassFindsNothing() throws {
        var numbers = Numbers(state: 77)
        var (first, second) = (0, 0)
        for _ in 0..<300 {
            let sheet = SmallSheet.withRepeats(&numbers)
            let formats = sheet.formats
            let plan = try plan(formats)
            let before = Dictionary(
                uniqueKeysWithValues: sheet.items.enumerated().map { ($0.offset, $0.element.areas) })
            let after = try ranges(formats, plan)
            for row in 1...12 {
                for column in 1...4 {
                    let cell = Cell(row: row, column: column)
                    #expect(sheet.view(cell, before) == sheet.view(cell, after))
                }
            }
            first += plan.merged.count
            second += try XLModulesTests.plan(sheet.after(after).formats).merged.count
        }
        #expect(first > 1_000)
        #expect(second * 1_000 <= first, "\(first) and \(second) more")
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

    /// Excel's order of different rules with one priority in one block depends on how many rules the sheet has.
    @Test func sheetsWithDifferentRulesOfOnePriorityStay() throws {
        var numbers = Numbers(state: 11)
        var (tied, merged) = (0, 0)
        for _ in 0..<500 {
            var formats = SheetFormats()
            for number in 0..<8 {
                var block = ConditionalBlock(
                    areas: [numbers.area(rows: 12, columns: 4)], isPivot: false, hasExtension: false)
                block.rules = (0..<Int.random(in: 1...4, using: &numbers)).map { place in
                    ConditionalRule(
                        type: "expression",
                        priority: number * 4 + (Int.random(in: 0...19, using: &numbers) == 0 ? 1 : place + 1),
                        attributes: [], formulas: ["$Z$\(Int.random(in: 1...3, using: &numbers))"],
                        hasExtension: Int.random(in: 0...9, using: &numbers) == 0)
                }
                formats.blocks.append(block)
            }
            let plan = try plan(formats)
            let frozen = formats.blocks.indices.filter { index in
                let rules = formats.blocks[index].rules
                return rules.indices.contains { a in
                    rules.indices.contains { b in
                        a < b && rules[a].priority == rules[b].priority
                            && (rules[a].formulas != rules[b].formulas || rules[a].hasExtension
                                || rules[b].hasExtension)
                    }
                }
            }
            #expect(frozen.isEmpty || (plan.edits.isEmpty && plan.merged.isEmpty))
            tied += frozen.isEmpty ? 0 : 1
            merged += plan.merged.count
        }
        #expect(tied > 100 && merged > 300)
    }

    /// The merge past a repeat, too, leaves a sheet alone if different rules of one element share a priority there.
    @Test func aTieStopsTheMergePastARepeat() throws {
        var formats = try sheet([("A1:A3", 1), ("A4:A6", 2), ("C1:C3", 7)])
        formats.blocks[1].rules.append(formats.blocks[1].rules[0])
        func rules(_ priorities: Int...) -> [ConditionalRule] {
            zip(["$Z$8", "$Z$9"], priorities).map {
                ConditionalRule(type: "expression", priority: $1, attributes: [], formulas: [$0], hasExtension: false)
            }
        }
        formats.blocks[2].rules = rules(7, 8)
        let merged = try plan(formats)
        #expect(merged.merged.map(\.how) == [.extended, .covered] && merged.kept.isEmpty)
        formats.blocks[2].rules = rules(7, 7)
        let tied = try plan(formats)
        #expect(tied.merged.isEmpty && tied.edits.isEmpty && tied.grown.isEmpty)
        #expect(tied.kept.map(\.reason) == [.ruleBetween, .ruleBetween])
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

    /// The budget is the one of the workbook: the sheet it ends on is left alone, and so are those after it.
    @Test func sheetsShareTheLimits() throws {
        let rows = try sheet((0..<40).map { ("B\($0 * 2 + 1)", $0 + 1) })
        let maker = ConditionalRuleKeyMaker(formats: SmallSheet.formats)
        let outcomes = rows.blocks.map { block in
            block.rules.map { maker.outcome(of: $0, in: block, pivotPriorities: []) }
        }
        let read = RuleMergeOptimizer.Read(
            part: PartName(rawValue: "/xl/worksheets/sheet1.xml"), name: .literal("a"), formats: rows,
            related: KeepAreas(), outcomes: outcomes, hasCellProblem: false)
        func limits(_ limits: RuleMergeOptimizer.Limits) throws -> [RuleMergeOptimizer.LimitReason?] {
            try RuleMergeOptimizer.merge([read, read, read], limits).map(\.limit)
        }
        var budget = WorkBudget(1_000_000)
        let plan = try RuleMerger.plan(rows, outcomes, &budget)
        let work = 1_000_000 - budget.left
        #expect(plan.merged.count == 39)
        #expect(try limits(.init()) == [nil, nil, nil])
        #expect(try limits(.init(work: work * 3)) == [nil, nil, nil])
        #expect(try limits(.init(work: work * 3 - 1)) == [nil, nil, .tooManyComparisons])
        #expect(try limits(.init(work: work - 1)) == [.tooManyComparisons, .tooManyComparisons, .tooManyComparisons])
        let pairs = try #require(RuleMergeOptimizer.merge([read], .init()).first).pairs(limit: .max)
        #expect(try limits(.init(pairs: pairs * 2)) == [nil, nil, .tooManyZones])
        #expect(try limits(.init(pairs: pairs - 1)) == [.tooManyZones, .tooManyZones, .tooManyZones])
    }

    /// Few rules, much to compare: the cancellation is seen where the budget is spent, and it is not a limit.
    @Test func aCancelledComparisonStops() async throws {
        let many = (0..<4_000).map { "\(["A", "C", "E", "G"][$0 % 4])\($0 / 4 * 2 + 1)" }.joined(separator: " ")
        let rows = try sheet([(many, 1), (many.replacing("A", with: "I"), 2)])
        let task = Task { () -> Bool in
            while !Task.isCancelled { await Task.yield() }
            var work = WorkBudget(50_000_000)
            let error = #expect(throws: WorkBudget.Exceeded.self) {
                while true { try work.spend(1_000) }
            }
            return error != nil && work.left > 49_000_000
        }
        task.cancel()
        #expect(await task.value)
        let merge = Task { () -> Bool in
            while !Task.isCancelled { await Task.yield() }
            do {
                _ = try plan(rows)
                return false
            } catch {
                return error is CancellationError
            }
        }
        merge.cancel()
        #expect(await merge.value)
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
        #expect(compared == 38)
    }

    /// A sheet L2 could not check, or one that takes too long, is not offered, and the user is told why.
    @Test(
        arguments: [
            (RuleMergeOptimizer.Limits(pairs: 22), nil), (.init(pairs: 21), .tooManyZones),
            (.init(work: 1), .tooManyComparisons),
        ] as [(RuleMergeOptimizer.Limits, RuleMergeOptimizer.LimitReason?)])
    func limits(limits: RuleMergeOptimizer.Limits, reason: RuleMergeOptimizer.LimitReason?) async throws {
        let (package, context) = try #require(await opened(Fixtures.url("RANGE-003/pos_covered.xlsx")))
        // rules 1 and 2 on B1:B10, rule 3 on B3:B4: 2, 3 and 2 pairs before, three times 2 after; besides them 5 for
        // "range × rule" of both versions and 1, 2, 1 for the ranges active in the three bands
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

// MARK: - the written copy

/// `Tools/range003_measure.py` on one workbook: the digest of every sheet it would change. Reads only.
private enum Reference {
    struct Sheet: Decodable {
        let part: String
        /// nil: the script cannot read the sheet.
        let sha256: String?
    }

    private static let script = """
        import hashlib, json, sys, zlib
        sys.path.insert(0, sys.argv[1])
        import range003_measure as F
        def has_rules(pkg, name):
            last = b""
            for chunk in F.R.entry_chunks(pkg, name):
                if b"cfRule" in last + chunk: return True
                last = chunk[-8:]
            return False
        pkg = F.P.Package(sys.argv[2])
        dxfs = F.dxfs_of(pkg)
        for name in F.sheet_parts(pkg):
            if not has_rules(pkg, name): continue
            try:
                sheet = F.Sheet(pkg.read(name), dxfs)
                F.decide(sheet, F.pivot_priorities(pkg, name))
                if all(r.alive and not r.changed for r in sheet.rules): continue
                digest = hashlib.sha256(F.edited_sheet(sheet)).hexdigest()
            except (ValueError, KeyError, zlib.error):
                digest = None
            print(json.dumps({"part": name, "sha256": digest}))
        """

    /// By `asciiLowercased` part name; nil: the script failed.
    static func sheets(_ file: URL) throws -> [String: Sheet]? {
        let tools = Fixtures.root.deletingLastPathComponent().deletingLastPathComponent().appending(path: "Tools")
        guard let output = run(["-c", script, tools.path, file.path]) else { return nil }
        let sheets = try output.split(separator: UInt8(ascii: "\n")).map {
            try JSONDecoder().decode(Sheet.self, from: Data($0))
        }
        return Dictionary(uniqueKeysWithValues: sheets.map { (PartName(rawValue: "/" + $0.part).asciiLowercased, $0) })
    }

    static let isAvailable = run(["-c", "import zipfile"]) != nil

    private static func run(_ arguments: [String]) -> Data? {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = ["python3", "-I"] + arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let data = try? output.fileHandleForReading.readToEnd()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? data ?? Data() : nil
    }
}

private func digest(_ source: some ByteSource) throws -> String {
    var hash = SHA256()
    var buffer = [UInt8](repeating: 0, count: 64 << 10)
    while case let count = try buffer.withUnsafeMutableBytes({ try source.read(into: $0) }), count > 0 {
        buffer.withUnsafeBytes { hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[..<count])) }
    }
    return hash.finalize().map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
}

private func edits(_ output: OptimizerOutput) -> [PartName: SheetEdit] {
    var found: [PartName: SheetEdit] = [:]
    for change in output.opportunities.first?.changeSet.changes ?? [] {
        if case .editSheet(let edit) = change.action { found[change.part] = edit }
    }
    return found
}

/// RANGE-003 alone, all the way: plan → Execution with L1 → the sheets against the reference → L2 → a second run.
private struct WrittenCopy {
    var sheets = 0
    /// Sheets with the bytes of the reference.
    var equal = 0
    /// Sheets where a rule with another range stands between two with the same one: the optimizer keeps the order of
    /// the rules and writes three elements, the script moves the third to the first and writes two.
    var equalWhenJoined = 0
    /// Sheets where a name of the workbook keeps rules apart, which the script knows nothing of: their plan without
    /// that check was cut and compared instead. Some of them are not offered at all.
    var equalWithoutNames = 0
    var removedRules: Int64 = 0
    var saved: Int64 = 0
    /// "sheet1.xml: reason", nothing of the content.
    var problems: [String] = []
    var writing = Duration.zero
    var checking = Duration.zero

    /// nil: nothing was offered. The copy is in `folder` only while this runs.
    static func make(of source: URL, in folder: URL) async throws -> WrittenCopy? {
        let gate = await preflight(source, limits: ReadLimits(), log: SilentLog())
        guard let context = gate.context, let package = gate.package, context.format.kind != .xlsb else { return nil }
        let output = try await RuleMergeOptimizer().propose(package, context: context)
        let edits = edits(output)
        guard let opportunity = output.opportunities.first else { return nil }

        let target = folder.appending(path: "\(UUID().uuidString).\(source.pathExtension)")
        defer { try? FileManager.default.removeItem(at: target) }
        var copy = WrittenCopy()
        let clock = ContinuousClock()
        let start = clock.now
        let report = try await Executor.execute(
            ExecutionRequest(
                plan: try Planner(policy: context.policy, opportunities: output.opportunities)
                    .plan(selection: [opportunity.id]),
                granted: Set(WriteConfirmation.allCases), destination: .sibling(target, overwrite: false),
                source: source),
            source: gate, progress: NoExecutionProgress())
        copy.writing = clock.now - start
        copy.saved = report.saved
        copy.sheets = edits.count
        if !report.l1.passed { copy.problems.append("L1") }
        guard Set(report.parts.filter { $0.kind == .edited }.map(\.part)) == Set(edits.keys) else {
            copy.problems.append("other parts")
            return copy
        }

        let after = await preflight(target, limits: ReadLimits(), log: SilentLog())
        guard let written = after.package, let writtenContext = after.context else {
            copy.problems.append("not opened")
            return copy
        }
        try await copy.compare(source, package, context, written, edits)
        try await copy.validate(package, context, written, writtenContext, edits)

        let again = try await RuleMergeOptimizer().propose(written, context: writtenContext)
        for part in Self.edits(again).keys { copy.problems.append("\(part.lastComponent): more to merge") }
        if again.findings != output.findings { copy.problems.append("findings of the second run") }
        return copy
    }

    private static func edits(_ output: OptimizerOutput) -> [PartName: SheetEdit] { XLModulesTests.edits(output) }

    private mutating func compare(
        _ source: URL, _ package: any ReadOnlyPackage, _ context: AnalysisContext, _ written: any ReadOnlyPackage,
        _ edits: [PartName: SheetEdit]
    ) async throws {
        guard let reference = try Reference.sheets(source) else {
            problems.append("no reference")
            return
        }
        let plain = try await RuleMergeOptimizer.sheets(package, context, checksNames: false)
        let plans = Dictionary(uniqueKeysWithValues: plain.map { ($0.part, $0.plan.edits) })
        let parts = Set(edits.keys).union(plans.keys.filter { reference[$0.asciiLowercased] != nil })
        for name in Set(reference.keys).subtracting(parts.map(\.asciiLowercased)).sorted() {
            problems.append("\(PartName(rawValue: name).lastComponent): not offered")
        }
        for part in parts.sorted(by: { $0.rawValue < $1.rawValue }) {
            guard let expected = reference[part.asciiLowercased]?.sha256 else {
                problems.append("\(part.lastComponent): not in the reference")
                continue
            }
            func isEqual(_ formats: [FormatBlockEdit]) throws -> Bool {
                let cut = try SheetCutter.locate(
                    SheetEdit(formats: Self.joined(formats)), in: package.stream(part), limits: context.limits)
                return try digest(PatchedSource(package.stream(part), patches: cut.patches)) == expected
            }
            if try digest(written.stream(part)) == expected {
                equal += 1
            } else if let formats = edits[part]?.formats, try isEqual(formats) {
                equalWhenJoined += 1
            } else if let formats = plans[part], formats != edits[part]?.formats ?? [], try isEqual(formats) {
                equalWithoutNames += 1
            } else {
                problems.append("\(part.lastComponent): bytes")
            }
        }
    }

    /// As the script does it: all rules of a block with one range in one element.
    private static func joined(_ edits: [FormatBlockEdit]) -> [FormatBlockEdit] {
        edits.map { edit in
            var groups: [FormatGroup] = []
            for group in edit.groups {
                if let index = groups.firstIndex(where: { $0.sqref == group.sqref }) {
                    groups[index] = FormatGroup(sqref: group.sqref, rules: groups[index].rules + group.rules)
                } else {
                    groups.append(group)
                }
            }
            return FormatBlockEdit(block: edit.block, rules: edit.rules, groups: groups)
        }
    }

    private mutating func validate(
        _ package: any ReadOnlyPackage, _ context: AnalysisContext, _ written: any ReadOnlyPackage,
        _ writtenContext: AnalysisContext, _ edits: [PartName: SheetEdit]
    ) async throws {
        func styles(_ package: any ReadOnlyPackage, _ context: AnalysisContext) throws -> L2Styles {
            let part = try L2Styles.part(graph: context.graph, mainPart: #require(context.format.mainPart))
            return try L2Styles.read(part.map { try package.stream($0) }, limits: context.limits)
        }
        let before = try styles(package, context)
        let after = try styles(written, writtenContext)
        let clock = ContinuousClock()
        let start = clock.now
        for (part, edit) in edits {
            for group in edit.formats {
                removedRules += Int64(group.rules - group.groups.reduce(0) { $0 + $1.rules.count })
            }
            let found = try await DeclaredChanges.check(
                part, source: L2SheetSource(part, in: package), copy: L2SheetSource(part, in: written),
                sourceStyles: before, copyStyles: after,
                related: L2Areas.related(to: part, graph: context.graph, package: package, limits: context.limits),
                edit: edit, limits: context.limits)
            if !found.isEmpty {
                problems.append("\(part.lastComponent): L2 \(Set(found.map { "\($0.check)" }).sorted())")
            }
        }
        checking = clock.now - start
    }
}

extension PartName {
    fileprivate var lastComponent: String { rawValue.split(separator: "/").last.map(String.init) ?? "" }
}

@Suite struct RANGE003WriteTests {
    @Test(.enabled(if: Reference.isAvailable, "python3 is not available"))
    func fixtures() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "RANGE-003-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var written = 0
        var sheets = 0
        for (file, expected) in try expectations("RANGE-003") {
            let copy = try await WrittenCopy.make(of: Fixtures.url("RANGE-003/\(file)"), in: folder)
            #expect((copy != nil) == expected["offered"]?.bool, "\(file)")
            guard let copy else { continue }
            #expect(copy.problems == [], "\(file)")
            #expect(copy.equal == copy.sheets, "\(file)")
            #expect(copy.removedRules == Int64(expected["sheet"]?["removed"]?.array?.count ?? 0), "\(file)")
            written += 1
            sheets += copy.sheets
        }
        #expect(written >= 16 && sheets >= written)
    }
}

// MARK: - sheets L2 cannot read

/// `Tests/Fixtures/RANGE-003-unreadable`: something is wrong with the first sheet, or with the styles.
@Suite struct RANGE003UnreadableTests {
    private static let folder = "RANGE-003-unreadable"
    private static let bad = PartName(rawValue: "/xl/worksheets/sheet1.xml")
    private static let good = PartName(rawValue: "/xl/worksheets/sheet2.xml")

    /// The sheet is left alone with a finding, the other one is cleaned, and the copy passes L1 and L2.
    @Test func theRestOfTheBookIsWritten() async throws {
        let fixtures = try expectations(Self.folder)
        #expect(fixtures.count == 25)
        for (file, expected) in fixtures {
            let source = Fixtures.url("\(Self.folder)/\(file)")
            let gate = await preflight(source, limits: ReadLimits(), log: SilentLog())
            let context = try #require(gate.context, "\(file)")
            let package = try #require(gate.package, "\(file)")
            let output = try await RuleMergeOptimizer().propose(package, context: context)
            if expected["unreadable"]?.string == "styles" {
                #expect(output.opportunities.isEmpty, "\(file)")
                #expect(output.findings.map(\.code.rawValue) == ["A-05.partUnreadable"], "\(file)")
                continue
            }
            if expected["unreadable"]?.string == "nothing" {
                #expect(output.findings.isEmpty && edits(output).count == 2, "\(file)")
                continue
            }
            if expected["unreadable"]?.string == "extension" {
                #expect(output.findings.isEmpty && Array(edits(output).keys) == [Self.good], "\(file)")
                continue
            }
            #expect(output.findings.map(\.code.rawValue) == ["RANGE-003.unreadableSheet"], "\(file)")
            #expect(output.findings.first?.subjects == [.sheet(.part(Self.bad))], "\(file)")
            #expect(Array(edits(output).keys) == [Self.good], "\(file)")
            guard let opportunity = output.opportunities.first else { continue }

            let target = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).xlsx")
            defer { try? FileManager.default.removeItem(at: target) }
            let report = try await Executor.execute(
                ExecutionRequest(
                    plan: try Planner(policy: context.policy, opportunities: output.opportunities)
                        .plan(selection: [opportunity.id]),
                    granted: Set(WriteConfirmation.allCases), destination: .sibling(target, overwrite: false),
                    source: source),
                source: gate, progress: NoExecutionProgress())
            #expect(report.l1.passed && report.l2?.differences.isEmpty == true, "\(file)")
            let (written, _) = try #require(await opened(target))
            #expect(try digest(written.stream(Self.bad)) == digest(package.stream(Self.bad)), "\(file)")
            #expect(try digest(written.stream(Self.good)) != digest(package.stream(Self.good)), "\(file)")
        }
    }

    /// Not one sheet is left out for nothing: written all the same, it is refused by the cutter or by L2.
    @Test func eachOfThemWouldBeRefused() async throws {
        for (file, expected) in try expectations(Self.folder)
        where expected["unreadable"]?.string != "extension" {
            let (package, context) = try #require(await opened(Fixtures.url("\(Self.folder)/\(file)")))
            let sheet = try #require(
                try await RuleMergeOptimizer.sheets(package, context).first { $0.part == Self.bad }, "\(file)")
            #expect(!sheet.plan.edits.isEmpty, "\(file)")
            let edit = SheetEdit(formats: sheet.plan.edits)
            let isFine = expected["unreadable"]?.string == "nothing"
            #expect(try await isAccepted(edit, package, context) == isFine, "\(file)")
        }
    }

    /// Every operation of 0.3 at once: what stands among the rules stops RANGE-003 on that sheet and nothing else.
    @Test(arguments: [
        ("comment_after_rules", "<!-- 1 -->"), ("instruction_after_rules", "<?a b?>"),
        ("foreign_after_rules", "<z:note xmlns:z=\"urn:z\"/>"), ("foreign_attribute_in_rule", " z:a=\"1\""),
        ("xml_space", nil),
    ])
    func allOperationsAreWritten(file: String, stays: String?) async throws {
        let source = Fixtures.url("\(Self.folder)/\(file).xlsx")
        let gate = await preflight(source, limits: ReadLimits(), log: SilentLog())
        let context = try #require(gate.context)
        let package = try #require(gate.package)
        var opportunities: [OptimizationOpportunity] = []
        for optimizer in ModuleCatalog.optimizers03 {
            opportunities += try await optimizer.propose(package, context: context).opportunities
        }
        #expect(Set(opportunities.map(\.module.rawValue)).isSuperset(of: ["PKG-001", "RANGE-001", "RANGE-003"]))
        let target = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).xlsx")
        defer { try? FileManager.default.removeItem(at: target) }
        let report = try await Executor.execute(
            ExecutionRequest(
                plan: try Planner(policy: context.policy, opportunities: opportunities)
                    .plan(selection: Set(opportunities.map(\.id))),
                granted: Set(WriteConfirmation.allCases), destination: .sibling(target, overwrite: false),
                source: source),
            source: gate, progress: NoExecutionProgress())
        #expect(report.l1.passed && report.l2?.differences.isEmpty == true)

        let (written, _) = try #require(await opened(target))
        let text = try content(written.stream(Self.bad))
        #expect(!text.contains("<row r=\"30\""))  // RANGE-001
        if let stays {
            #expect(text.contains(stays) && text.contains("sqref=\"A4:A6\""))
        } else {
            #expect(text.components(separatedBy: "<cfRule").count == 2)
            #expect(text.contains("<formula xml:space=\"preserve\">A1&gt;5</formula>"))
            #expect(text.contains("sqref=\"A1:A9\""))
        }
        #expect(try content(written.stream(Self.good)).components(separatedBy: "<cfRule").count == 2)
    }

    private func content(_ source: some ByteSource) throws -> String {
        var bytes: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        while case let count = try buffer.withUnsafeMutableBytes({ try source.read(into: $0) }), count > 0 {
            bytes += buffer[..<count]
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private func isAccepted(
        _ edit: SheetEdit, _ package: any ReadOnlyPackage, _ context: AnalysisContext
    ) async throws -> Bool {
        let limits = context.limits
        do {
            let cut = try SheetCutter.locate(edit, in: package.stream(Self.bad), limits: limits)
            let part = try L2Styles.part(graph: context.graph, mainPart: #require(context.format.mainPart))
            let styles = try L2Styles.read(part.map { try package.stream($0) }, limits: limits)
            let related = try L2Areas.related(
                to: Self.bad, graph: context.graph, package: package, limits: limits)
            let copy = L2SheetSource { () throws(PartReadError) -> any ByteSource in
                PatchedSource(try package.stream(Self.bad), patches: cut.patches)
            }
            return try await DeclaredChanges.check(
                Self.bad, source: L2SheetSource(Self.bad, in: package), copy: copy, sourceStyles: styles,
                copyStyles: styles, related: related, edit: edit, limits: limits
            ).isEmpty
        } catch is SheetCutError {
            return false
        } catch is PartReadError {
            return false
        }
    }

    /// Nothing to merge on the sheet: nobody needs to hear of its markup.
    @Test func noFindingWithoutDuplicates() async throws {
        let xml =
            "<worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><dimension/><sheetData/>"
            + "<conditionalFormatting sqref=\"A1\"><cfRule type=\"expression\" priority=\"1\"><formula>A1&gt;5</formula>"
            + "</cfRule><cfRule type=\"expression\" priority=\"2\"><formula>A1&gt;6</formula></cfRule>"
            + "</conditionalFormatting></worksheet>"
        try await withFile(zip(smallWorkbook(sheet: xml)), extension: "xlsx") { url in
            let (package, context) = try #require(await opened(url))
            let output = try await RuleMergeOptimizer().propose(package, context: context)
            #expect(output.opportunities.isEmpty && output.findings.isEmpty)
        }
    }

    /// Names past the limit, and a memo that is full: the workbook is too large, said by both modules.
    @Test(arguments: [true, false])
    func aWorkbookOverTheLimits(byNames: Bool) async throws {
        let text = String(repeating: "1", count: 1_000_000)
        let names = (0..<(byNames ? 34 : 1)).map { "<definedName name=\"n_\($0)\">\(text)</definedName>" }.joined()
        let main = "http://schemas.openxmlformats.org/"
        let workbook =
            "<workbook xmlns=\"\(main)spreadsheetml/2006/main\" xmlns:r=\"\(main)officeDocument/2006/relationships\">"
            + "<sheets><sheet name=\"S\" sheetId=\"1\" r:id=\"r1\"/></sheets><definedNames>\(names)</definedNames></workbook>"
        func block(_ row: Int) -> String {
            "<conditionalFormatting sqref=\"A\(row)\"><cfRule type=\"expression\" priority=\"\(row)\">"
                + "<formula>A\(row)&gt;5</formula></cfRule></conditionalFormatting>"
        }
        let entries = smallWorkbook(
            workbook: workbook,
            sheet: "<worksheet xmlns=\"\(main)spreadsheetml/2006/main\"><sheetData/>\(block(1))\(block(2))</worksheet>")
        try await withFile(zip(entries), extension: "xlsx") { url in
            let (package, whole) = try #require(await opened(url))
            let context = AnalysisContext(
                format: whole.format, policy: whole.policy, index: whole.index, graph: whole.graph,
                ownership: whole.ownership, sheets: whole.sheets, limits: whole.limits, budget: whole.budget,
                log: whole.log, memo: AnalysisMemo(limit: byNames ? .bookLimit : MemoCost(areas: 1)))
            let output = try await RuleMergeOptimizer().propose(package, context: context)
            #expect(output.opportunities.isEmpty)
            #expect(output.findings.map(\.code.rawValue) == ["RANGE-001.limitExceeded"])
            let analysis = try await RangeAnalyzer().analyze(package, context: context)
            #expect(analysis.findings == output.findings)
            #expect(analysis.report.sheets.map(\.formatting) == [.limitExceeded])
        }
    }
}

// MARK: - the corpus run

// XLOPT_MERGE_LIST: one book per line, "corpus<TAB>absolute path<TAB>name" (private names are cNNN only).
// XLOPT_MERGE_OUT: a JSON Lines file, one row per book: part names, reasons, counts and digests, never content.
// XLOPT_MERGE_COPIES: a folder for the copies; every book is written, compared and its copy deleted at once.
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
        "readable": sheet.isReadable,
        "groups": sheet.plan.edits.reduce(0) { $0 + max(0, $1.groups.count - 1) },
    ]
}

@Suite struct RANGE003CorpusTests {
    private static let hasList = environment["XLOPT_MERGE_LIST"] != nil && environment["XLOPT_MERGE_OUT"] != nil

    private static func books() throws -> [(url: URL, name: String)] {
        let list = try #require(environment["XLOPT_MERGE_LIST"])
        return try String(contentsOf: URL(filePath: list), encoding: .utf8).split(separator: "\n").compactMap { line in
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            return fields.count == 3 ? (URL(filePath: fields[1]), fields[2]) : nil
        }
    }

    @Test(.enabled(if: hasList && environment["XLOPT_MERGE_COPIES"] == nil))
    func decisions() async throws {
        let out = try #require(environment["XLOPT_MERGE_OUT"])
        var rows = Data()
        for (url, name) in try Self.books() {
            var book: [String: Any] = ["name": name]
            if let (package, context) = await opened(url), context.format.kind != .xlsb {
                // the reference knows nothing of names
                book["plain"] = try await RuleMergeOptimizer.sheets(package, context, checksNames: false).map(row)
                // everything is read by now: what is left is the keys and the decisions of the whole workbook
                let start = ContinuousClock.now
                let sheets = try await RuleMergeOptimizer.sheets(package, context)
                book["milliseconds"] = (ContinuousClock.now - start) / .milliseconds(1)
                book["named"] = try sheets.map(row)
                let analysis = try await RangeAnalyzer().analyze(package, context: context)
                book["repeated"] = analysis.report.sheets.reduce(0) { $0 + ($1.rules?.repeated ?? 0) }
                book["offered"] = try await RuleMergeOptimizer().propose(package, context: context).opportunities.count
            }
            rows.append(try JSONSerialization.data(withJSONObject: book, options: [.sortedKeys]))
            rows.append(UInt8(ascii: "\n"))
        }
        try rows.write(to: URL(filePath: out))
    }

    @Test(.enabled(if: hasList && environment["XLOPT_MERGE_COPIES"] != nil))
    func copies() async throws {
        let out = try #require(environment["XLOPT_MERGE_OUT"])
        let folder = URL(filePath: try #require(environment["XLOPT_MERGE_COPIES"]))
        var rows = Data()
        for (url, name) in try Self.books() {
            var book: [String: Any] = ["name": name]
            do {
                if let copy = try await WrittenCopy.make(of: url, in: folder) {
                    book["sheets"] = copy.sheets
                    book["equal"] = copy.equal
                    book["equalWhenJoined"] = copy.equalWhenJoined
                    book["equalWithoutNames"] = copy.equalWithoutNames
                    book["removed"] = copy.removedRules
                    book["saved"] = copy.saved
                    book["problems"] = copy.problems
                    book["writing"] = copy.writing / .milliseconds(1)
                    book["checking"] = copy.checking / .milliseconds(1)
                }
            } catch let error as ExecutionError {
                // the name of the case only: an error may hold a path
                book["problems"] = ["refused: " + String("\(error)".prefix { $0 != "(" })]
            }
            #expect((book["problems"] as? [String] ?? []).isEmpty, "\(name)")
            rows.append(try JSONSerialization.data(withJSONObject: book, options: [.sortedKeys]))
            rows.append(UInt8(ascii: "\n"))
        }
        try rows.write(to: URL(filePath: out))
    }
}
