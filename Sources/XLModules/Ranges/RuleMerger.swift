import XLCore

/// How a rule went (RANGE-003, 2.4 and 2.5).
enum RuleMerge: String, Sendable, CaseIterable { case covered, extended, exactCopy }

/// Why a rule stays.
enum KeptRuleReason: String, Sendable, CaseIterable {
    /// It repeats another rule all the same.
    case ruleBetween, baseCellMoves, tooManyRanges, wholeRangeRule
    /// It is never compared.
    case pivot, `extension`, randomFunction, unreadableFormula, unknownType

    init(_ refusal: ConditionalRuleKey.Refusal) {
        self =
            switch refusal {
            case .unknownType: .unknownType
            case .pivot: .pivot
            case .extension: .extension
            case .randomFunction: .randomFunction
            case .unreadableFormula: .unreadableFormula
            }
    }
}

/// What RANGE-003 does on one sheet. Rules are numbered in document order.
struct RuleMergePlan: Sendable, Equatable {
    struct Merged: Sendable, Equatable {
        let rule, survivor: Int
        let how: RuleMerge
    }

    struct Kept: Sendable, Equatable {
        let rule: Int
        let reason: KeptRuleReason
    }

    var rulesBefore = 0
    var rulesAfter: Int { rulesBefore - merged.count }
    /// Both by priority, then in document order.
    var merged: [Merged] = []
    var kept: [Kept] = []
    /// `SheetEdit.formats`.
    var edits: [FormatBlockEdit] = []
    /// The new ranges, by rule; the other rules keep theirs.
    var grown: [Int: [CellArea]] = [:]

    /// The ranges of the rules that are left, in document order.
    func areas(in formats: SheetFormats) -> [[CellArea]] {
        let gone = Set(merged.map(\.rule))
        return formats.blocks.flatMap { block in block.rules.map { _ in block.areas } }.enumerated().compactMap {
            gone.contains($0.offset) ? nil : grown[$0.offset] ?? $0.element
        }
    }
}

/// Joins the rules of one sheet that say the same (RANGE-003, 2.4 and 2.5).
///
/// Every step keeps the list of rules in force of every cell, repeats struck out: a rule goes only if an equal one
/// comes earlier, and an earlier rule gets new cells only if no other rule of those cells stands between the two.
struct RuleMerger {
    /// MS-XLSB 2.4.35: more ranges need another form of the record.
    static let maxRanges = 8_192
    /// Of a workbook: a few seconds of work at most; the largest one of the corpora takes a small part of it.
    static let workLimit = 100_000_000

    private struct Rule {
        let block: Int
        /// In its block.
        let number: Int
        let priority: Int
        var isAlive = true
        /// Equal numbers: the same rule. nil: not of the class `.cell`, or never compared.
        var kind: Int?
    }

    private enum Owner {
        /// All rules of the block: the ranges are listed once, however many rules share them.
        case block(Int)
        /// Cells a rule got by a merge.
        case rule(Int)
        /// An x14 rule; nil: no priority of its own, so it may stand anywhere.
        case extended(priority: Int?)
    }

    private let blocks: [ConditionalBlock]
    private var rules: [Rule] = []
    private var firstRule: [Int] = []  // by block
    /// Two x14 rules share a priority; which block they are in is not known here.
    private var hasExtendedTie = false
    private var owners = AreaIndex<Owner>()
    /// Of the rules something was compared with; the ranges of the others are those of their block.
    private var cells: [Int: CellSet] = [:]
    private var grown: Set<Int> = []
    private var work: WorkBudget
    private var plan = RuleMergePlan()

    /// - Parameters:
    ///   - outcomes: by block and rule of `formats`.
    ///   - work: one for all sheets of a workbook, which come in its order: the same ones are left alone every time.
    /// - Throws: `WorkBudget.Exceeded`: the sheet is left alone. `CancellationError`.
    static func plan(
        _ formats: SheetFormats, _ outcomes: [[ConditionalRuleKey.Outcome]], _ work: inout WorkBudget
    ) throws -> RuleMergePlan {
        guard formats.problem == nil, outcomes.map(\.count) == formats.blocks.map(\.rules.count) else {
            return RuleMergePlan(rulesBefore: formats.ruleCount)
        }
        var merger = RuleMerger(formats, work)
        defer { work = merger.work }
        do {
            try merger.run(outcomes.flatMap { $0 })
        } catch is WorkBudget.Exceeded {
            try Task.checkCancellation()
            throw WorkBudget.Exceeded()
        }
        merger.collectEdits()
        return merger.plan
    }

    private init(_ formats: SheetFormats, _ work: WorkBudget) {
        blocks = formats.blocks
        self.work = work
        for (index, block) in blocks.enumerated() {
            firstRule.append(rules.count)
            rules += block.rules.enumerated().map {
                Rule(block: index, number: $0.offset, priority: $0.element.priority)
            }
            for area in block.areas { owners.insert(area, .block(index)) }
        }
        plan.rulesBefore = rules.count
        // the priority of a pair is on the main rule
        let paired = Set(blocks.flatMap { $0.rules.flatMap(\.extensionIDs) })
        var extendedPriorities: Set<Int> = []
        for rule in formats.extended {
            if rule.priority == nil, let id = rule.id, paired.contains(id) { continue }
            if let priority = rule.priority, !extendedPriorities.insert(priority).inserted { hasExtendedTie = true }
            for area in rule.areas ?? [KeepAreas.wholeSheet] { owners.insert(area, .extended(priority: rule.priority)) }
        }
    }

    // MARK: decisions

    private struct Copy: Hashable {
        let key: ConditionalRuleKey
        let cells: [CellArea]
    }

    /// Whether some block has two different rules of one priority. Which of them Excel takes first depends on how many
    /// rules the whole sheet has (checked in Excel, 23.12.2026: one more rule on empty cells changes colours), so the
    /// sheet is left as it is. Between blocks the order of the file counts.
    private func hasTiedBlock(_ outcomes: [ConditionalRuleKey.Outcome]) -> Bool {
        if hasExtendedTie { return true }
        /// nil: never compared, so unlike any other.
        func key(_ rule: Int) -> ConditionalRuleKey? {
            guard case .key(let key) = outcomes[rule], key.ruleClass != .drawing else { return nil }
            return key
        }
        for (index, block) in blocks.enumerated() {
            var first: [Int: Int] = [:]
            for rule in firstRule[index]..<(firstRule[index] + block.rules.count) {
                guard let other = first[rules[rule].priority] else {
                    first[rules[rule].priority] = rule
                    continue
                }
                if key(rule) == nil || key(rule) != key(other) { return true }
            }
        }
        return false
    }

    private mutating func run(_ outcomes: [ConditionalRuleKey.Outcome]) throws {
        let isTied = hasTiedBlock(outcomes)
        var survivors: [ConditionalRuleKey: [Int]] = [:]
        var copies: [Copy: Int] = [:]
        var seen: Set<ConditionalRuleKey> = []
        var kinds: [ConditionalRuleKey: Int] = [:]
        for (rule, outcome) in outcomes.enumerated() {
            if case .key(let key) = outcome, key.ruleClass == .cell {
                rules[rule].kind = kinds[key, default: kinds.count]
                kinds[key] = rules[rule].kind
            }
        }
        let order = rules.indices.sorted { (rules[$0].priority, $0) < (rules[$1].priority, $1) }
        for (step, rule) in order.enumerated() {
            if step % 256 == 0 { try Task.checkCancellation() }
            switch outcomes[rule] {
            case .refused(let refusal):
                plan.kept.append(.init(rule: rule, reason: KeptRuleReason(refusal)))
            case .key(let key) where isTied && key.ruleClass != .drawing:
                if !seen.insert(key).inserted { plan.kept.append(.init(rule: rule, reason: .ruleBetween)) }
            case .key(let key) where key.ruleClass == .cell:
                try join(rule, key, &survivors[key, default: []])
            case .key(let key):
                let isRepeated = !seen.insert(key).inserted
                if key.ruleClass == .range {
                    let areas = blocks[rules[rule].block].areas
                    try work.spend(areas.count)
                    let copy = Copy(key: key, cells: try CellSet.canonical(areas, &work))
                    if let first = copies[copy] {
                        remove(rule, first, .exactCopy)
                        continue
                    }
                    copies[copy] = rule
                }
                if isRepeated { plan.kept.append(.init(rule: rule, reason: .wholeRangeRule)) }
            }
        }
    }

    private mutating func remove(_ rule: Int, _ survivor: Int, _ how: RuleMerge) {
        rules[rule].isAlive = false
        plan.merged.append(.init(rule: rule, survivor: survivor, how: how))
    }

    private mutating func join(_ rule: Int, _ key: ConditionalRuleKey, _ survivors: inout [Int]) throws {
        var reason: KeptRuleReason?
        for survivor in survivors {
            switch try attempt(rule, survivor, key) {
            case .success(let how): return remove(rule, survivor, how)
            case .failure(let obstacle): reason = reason ?? obstacle.reason
            }
        }
        if let reason { plan.kept.append(.init(rule: rule, reason: reason)) }
        survivors.append(rule)
    }

    private struct Obstacle: Error {
        let reason: KeptRuleReason
    }

    private mutating func attempt(
        _ rule: Int, _ survivor: Int, _ key: ConditionalRuleKey
    ) throws(WorkBudget.Exceeded) -> Result<RuleMerge, Obstacle> {
        let (fresh, firstRow, firstColumn) = try missing(from: rule, in: survivor)
        if fresh.isEmpty { return .success(.covered) }
        if try isBetween(survivor, rule, on: fresh) { return .failure(Obstacle(reason: .ruleBetween)) }
        let movesRows = key.usesRelativeRows && fresh.contains { $0.firstRow < firstRow }
        let movesColumns = key.usesRelativeColumns && fresh.contains { $0.firstColumn < firstColumn }
        if movesRows || movesColumns { return .failure(Obstacle(reason: .baseCellMoves)) }
        return try grow(survivor, by: fresh) ? .success(.extended) : .failure(Obstacle(reason: .tooManyRanges))
    }

    /// The cells of `rule` that `survivor` does not have, and the base cell of `survivor`.
    private mutating func missing(
        from rule: Int, in survivor: Int
    ) throws(WorkBudget.Exceeded) -> (fresh: [CellArea], firstRow: Int, firstColumn: Int) {
        let areas = blocks[rules[rule].block].areas
        try work.spend(areas.count)
        let set: CellSet
        if let known = cells[survivor] {
            set = known
        } else {
            let own = blocks[rules[survivor].block].areas
            try work.spend(own.count)
            set = CellSet(own)
            cells[survivor] = set
        }
        return (try set.missing(from: areas, &work), set.firstRow, set.firstColumn)
    }

    /// Whether a rule other than `rule` in force on some cell of `areas` has a priority from the one of `survivor` to
    /// the one of `rule`, both included: the order of equal priorities is not known. A repeat of `rule` is no other
    /// rule: with nothing else between, the first of the equal ones moves past nothing.
    private mutating func isBetween(
        _ survivor: Int, _ rule: Int, on areas: [CellArea]
    ) throws(WorkBudget.Exceeded) -> Bool {
        let range = rules[survivor].priority...rules[rule].priority
        func stands(_ other: Int) -> Bool {
            other != survivor && other != rule && rules[other].isAlive && rules[other].kind != rules[rule].kind
                && range.contains(rules[other].priority)
        }
        var work = self.work
        defer { self.work = work }
        for area in areas {
            let isFound = try owners.contains(sharing: area, &work) { (_, owner, work) throws(WorkBudget.Exceeded) in
                switch owner {
                case .block(let block):
                    let first = firstRule[block]
                    let count = blocks[block].rules.count
                    try work.spend(count)
                    return (first..<(first + count)).contains(where: stands)
                case .rule(let other): return stands(other)
                case .extended(let priority): return priority.map(range.contains) ?? true
                }
            }
            if isFound { return true }
        }
        return false
    }

    /// False: too many ranges, nothing has changed.
    private mutating func grow(_ survivor: Int, by fresh: [CellArea]) throws(WorkBudget.Exceeded) -> Bool {
        // out of the dictionary, so that adding does not copy it
        guard var set = cells.removeValue(forKey: survivor) else { return false }
        if set.count + fresh.count > Self.maxRanges {
            // only joining could make them few enough
            if fresh.count == 1, try !set.hasNeighbour(of: fresh[0], &work) {
                cells[survivor] = set
                return false
            }
            // a copy of the whole set, most often for nothing
            try work.spend(4 * CellSet.searchCost * (set.count + fresh.count))
            var joined = set
            for area in fresh { try joined.add(area, &work) }
            guard joined.count <= Self.maxRanges else {
                cells[survivor] = set
                return false
            }
            set = joined
        } else {
            for area in fresh { try set.add(area, &work) }
        }
        cells[survivor] = set
        grown.insert(survivor)
        for area in fresh { owners.insert(area, .rule(survivor)) }
        return true
    }

    // MARK: edits

    /// Neighbours with the same ranges share an element. The rules are never put in another order: the order of
    /// equal priorities is not known.
    private mutating func collectEdits() {
        for rule in grown { plan.grown[rule] = cells[rule]?.areas }
        for (index, block) in blocks.enumerated() {
            let numbers = firstRule[index]..<(firstRule[index] + block.rules.count)
            let alive = numbers.filter { rules[$0].isAlive }
            guard alive.count < numbers.count || alive.contains(where: grown.contains) else { continue }
            let own = alive.allSatisfy(grown.contains) ? "" : Self.sqref(block.areas)
            var groups: [(sqref: String, rules: [Int])] = []
            for rule in alive {
                let sqref = grown.contains(rule) ? Self.sqref(cells[rule]?.areas ?? block.areas) : own
                if groups.last?.sqref == sqref {
                    groups[groups.count - 1].rules.append(rules[rule].number)
                } else {
                    groups.append((sqref, [rules[rule].number]))
                }
            }
            plan.edits.append(
                FormatBlockEdit(
                    block: index, rules: block.rules.count,
                    groups: groups.map { FormatGroup(sqref: $0.sqref, rules: $0.rules) }))
        }
    }

    private static func sqref(_ areas: [CellArea]) -> String {
        areas.map(\.reference).joined(separator: " ")
    }
}
