// RANGE-003 — duplicate rules of conditional formatting (techcard RANGE-003, design 3.2, ADR-0012).
//
// Detection only: `SheetCutter` edits the sheets. What is found A-05 reports; findings of this module say why a sheet
// with something to merge is left alone.

import XLCore
import XLPackage

/// Offers to join equal rules of conditional formatting into one with a common range. MEDIUM, `tidy`: worth
/// writing even when the file gets no smaller.
public struct RuleMergeOptimizer: Optimizer {
    public static let moduleID = ModuleID(rawValue: "RANGE-003")
    public var id: ModuleID { Self.moduleID }

    /// Confirmations the user has refused: the finding of A-05 is all that is left then.
    private let declined: Set<WriteConfirmation>
    private let limits: Limits

    public init(declined: Set<WriteConfirmation> = []) {
        self.init(declined: declined, limits: Limits())
    }

    init(declined: Set<WriteConfirmation> = [], limits: Limits) {
        self.declined = declined
        self.limits = limits
    }

    struct Limits: Sendable {
        var work = RuleMerger.workLimit
        /// Of L2 on one sheet: past it the copy is refused. Here all sheets of a workbook share it.
        var pairs = FormatZones.pairLimit
    }

    /// The second argument of the finding `limitExceeded`.
    enum LimitReason: String, Sendable, CaseIterable {
        /// L2 could not check the sheet: too many pairs "zone × rule" (design 3.2, 5.4).
        case tooManyZones
        /// Comparing the ranges takes too long.
        case tooManyComparisons
    }

    public func propose(_ package: any ReadOnlyPackage, context: AnalysisContext) async throws -> OptimizerOutput {
        try Task.checkCancellation()
        guard context.policy.writeScope == .full, context.policy.writeBlockers.isEmpty,
            context.format.kind != .xlsb, !declined.contains(.conditionalFormatMerge)
        else { return OptimizerOutput() }

        guard case .sheets(let sheets) = try await Self.plans(package, context, limits: limits) else {
            // the finding of A-05 for the same reason: nothing of the workbook is checked
            let factory = FindingFactory(module: RangeTrimOptimizer.moduleID)
            return OptimizerOutput(findings: [factory.finding("limitExceeded", .warning)])
        }
        var findings = sheets.compactMap(Self.finding)
        var changes = sheets.filter { $0.limit == nil && $0.isReadable && !$0.plan.edits.isEmpty }
        if !changes.isEmpty, let styles = try await FormatBlockCheck.unreadableStyles(of: package, context: context) {
            findings.append(styles.finding)
            changes = []
        }
        guard !changes.isEmpty else { return OptimizerOutput(findings: findings) }
        let bytes = changes.reduce(Int64(0)) { $0 + $1.savedBytes(context) }
        let opportunity = OptimizationOpportunity(
            id: OpportunityID(rawValue: id.rawValue), module: id, risk: .medium,
            confirmations: [.conditionalFormatMerge],
            heuristic: SizeEstimate(bytes: bytes, confidence: Fixed1(rounding: 0.5)),
            changeSet: ChangeSet(
                changes.map { PartChange(part: $0.part, action: .editSheet(SheetEdit(formats: $0.plan.edits))) }),
            benefit: .tidy)
        return OptimizerOutput(opportunities: [opportunity], findings: findings)
    }

    private static func finding(_ sheet: Sheet) -> Finding? {
        let factory = FindingFactory(module: moduleID)
        let subjects: [ObjectRef] = [.sheet(.part(sheet.part))]
        if let limit = sheet.limit {
            return factory.finding(
                "limitExceeded", .warning, arguments: [sheet.name, .literal(limit.rawValue)], subjects: subjects)
        }
        if sheet.isReadable { return nil }
        return factory.finding("unreadableSheet", .warning, arguments: [sheet.name], subjects: subjects)
    }

    struct Sheet: Sendable {
        let part: PartName
        let name: TextArgument
        let formats: SheetFormats
        var plan: RuleMergePlan
        /// Why the plan is not offered.
        var limit: LimitReason?
        /// False: there is something to merge, but L2 could not read the sheet, or the write would refuse it.
        var isReadable = true

        /// The pairs "zone × rule" L2 goes through. It cuts the zones of both versions at the edges of both, so they
        /// are counted together: one by one they could come out too few.
        func pairs(limit: Int) -> Int {
            let extended = formats.extended.map { $0.areas ?? [KeepAreas.wholeSheet] }
            let source = formats.blocks.flatMap { block in block.rules.map { _ in block.areas } }
            return FormatZones.pairs(of: source + extended + plan.areas(in: formats) + extended, limit: limit)
        }

        /// Before the dry-run: the text of what goes, less the longer ranges, at the compression of the sheet.
        fileprivate func savedBytes(_ context: AnalysisContext) -> Int64 {
            let rules = formats.blocks.flatMap(\.rules)
            var bytes = 0
            for merged in plan.merged { bytes += Self.length(rules[merged.rule]) }
            for edit in plan.edits {
                let before = 50 + formats.blocks[edit.block].areas.reduce(0) { $0 + $1.reference.utf8.count + 1 }
                bytes += before - edit.groups.reduce(0) { $0 + 50 + $1.sqref.utf8.count }
            }
            guard bytes > 0, let entry = context.index.entry(for: part), entry.uncompressedSize > 0 else { return 0 }
            return Int64(Double(bytes) * Double(entry.compressedSize) / Double(entry.uncompressedSize))
        }

        private static func length(_ rule: ConditionalRule) -> Int {
            let attributes = rule.attributes.reduce(0) { $0 + $1.name.utf8.count + $1.value.utf8.count + 4 }
            return 40 + rule.type.utf8.count + attributes + rule.children.utf8.count
                + rule.formulas.reduce(0) { $0 + $1.utf8.count + 19 }
        }
    }

    enum Plans: Sendable {
        case sheets([Sheet])
        /// The workbook holds more names, ranges or rules than are kept.
        case limitExceeded
    }

    /// The plan of every worksheet with rules, in the order of the workbook; `limit` and `isReadable` say whether it
    /// may be offered. None when the styles or the names cannot be read.
    static func plans(
        _ package: any ReadOnlyPackage, _ context: AnalysisContext, limits: Limits = Limits(), checksNames: Bool = true
    ) async throws -> Plans {
        let maker: ConditionalRuleKeyMaker
        let names: WorkbookNames
        do {
            maker = ConditionalRuleKeyMaker(
                formats: try await RangeStyles.load(from: package, context: context).formats)
        } catch is PartReadError {
            return .sheets([])
        } catch is AnalysisMemoError {
            return .limitExceeded
        }
        do {
            names = try await WorkbookNames.load(from: package, context: context)
        } catch PartReadError.limitExceeded(_) {
            return .limitExceeded
        } catch is PartReadError {
            return .sheets([])
        } catch is AnalysisMemoError {
            return .limitExceeded
        }
        var seen: Set<PartName> = []
        let entries = context.sheets.entries.filter { entry in
            guard entry.kind == .worksheet, let part = entry.part else { return false }
            return seen.insert(part).inserted
        }
        let reads = try await forEachPart(entries, width: context.limits.maxConcurrentPartReads) { entry -> Read? in
            guard let part = entry.part else { return nil }
            let name: TextArgument = if case .value(let value) = entry.name { .sensitive(value) } else { .part(part) }
            do {
                let scan = try await SheetScanner.scan(part, of: package, context: context)
                guard scan.refusal == nil, !scan.isOverLimit, scan.formats.problem == nil,
                    scan.formats.ruleCount > 1
                else { return nil }
                let related = try await KeepAreas.load(sheet: part, from: package, context: context)
                let outcomes = outcomes(
                    of: scan.formats, on: part, related, maker, names: checksNames ? names : nil)
                return Read(
                    part: part, name: name, formats: scan.formats, related: related, outcomes: outcomes,
                    hasCellProblem: scan.cellProblem != nil)
            } catch is PartReadError {
                return nil
            } catch is AnalysisMemoError {
                return nil
            }
        }
        // which read met the limit depends on their order: one answer for all
        if await context.memo.isLimitExceeded { return .limitExceeded }
        let found = reads.compactMap { $0 }
        let merged = try Self.merge(found, limits)
        let sheets = try await forEachPart(
            Array(zip(found, merged)), width: context.limits.maxConcurrentPartReads
        ) { read, merged -> Sheet? in
            var sheet = merged
            guard !sheet.plan.edits.isEmpty, sheet.limit == nil else { return sheet }
            sheet.isReadable =
                try !read.hasCellProblem
                && FormatBlockCheck.passes(
                    read.part, edits: sheet.plan.edits, related: read.related, of: package, context: context)
            return sheet
        }
        return .sheets(sheets.compactMap { $0 })
    }

    /// What is known of a sheet with rules before they are compared.
    struct Read: Sendable {
        let part: PartName
        let name: TextArgument
        let formats: SheetFormats
        let related: KeepAreas
        let outcomes: [[ConditionalRuleKey.Outcome]]
        let hasCellProblem: Bool
    }

    /// One after another, for the limits are those of the workbook: the sheet they end on is left alone, and so are
    /// those after it that need any work.
    static func merge(_ reads: [Read], _ limits: Limits) throws -> [Sheet] {
        var work = WorkBudget(limits.work)
        var pairsLeft = limits.pairs
        return try reads.map { read in
            var sheet = Sheet(
                part: read.part, name: read.name, formats: read.formats,
                plan: RuleMergePlan(rulesBefore: read.formats.ruleCount))
            do {
                sheet.plan = try RuleMerger.plan(read.formats, read.outcomes, &work)
            } catch is WorkBudget.Exceeded {
                sheet.limit = .tooManyComparisons
                return sheet
            }
            guard !sheet.plan.edits.isEmpty else { return sheet }
            let pairs = sheet.pairs(limit: pairsLeft)
            // a cancelled count comes out too small
            try Task.checkCancellation()
            if pairs > pairsLeft { sheet.limit = .tooManyZones }
            pairsLeft = max(0, pairsLeft - pairs)
            return sheet
        }
    }

    /// The sheets of `plans`; none for a workbook over the limits.
    static func sheets(
        _ package: any ReadOnlyPackage, _ context: AnalysisContext, limits: Limits = Limits(), checksNames: Bool = true
    ) async throws -> [Sheet] {
        guard case .sheets(let sheets) = try await plans(package, context, limits: limits, checksNames: checksNames)
        else { return [] }
        return sheets
    }

    /// What may be compared with what, by block and rule. A-05 counts by the same answers.
    ///
    /// - Parameter names: nil: rules whose names draw a random number are not told apart (the reference script).
    static func outcomes(
        of formats: SheetFormats, on part: PartName, _ related: KeepAreas, _ maker: ConditionalRuleKeyMaker,
        names: WorkbookNames?
    ) -> [[ConditionalRuleKey.Outcome]] {
        let pivots = related.pivotPrioritiesUnknown ? nil : related.pivotPriorities
        var random = names.map { RandomNames(names: $0, localSheetId: $0.localSheetId(of: part)) }
        return formats.blocks.map { block in
            block.rules.map { rule in
                let outcome = maker.outcome(of: rule, in: block, pivotPriorities: pivots)
                guard case .key = outcome, let refusal = random?.refusal(of: rule.formulas) else { return outcome }
                return .refused(refusal)
            }
        }
    }
}

/// Finds the rules whose names draw a random number, by themselves or through other names: two draws are not one.
/// A name that cannot be followed to its end counts as unclear.
struct RandomNames {
    private struct Name: Hashable {
        let text: String
        let localSheetId: Int?
    }

    private enum Verdict { case clear, unclear, random }

    /// Longer chains are not followed.
    private static let maxDepth = 32

    let names: WorkbookNames
    /// nil: the names of the sheet are not known.
    let localSheetId: Int?
    private var known: [Name: Verdict] = [:]

    init(names: WorkbookNames, localSheetId: Int?) {
        self.names = names
        self.localSheetId = localSheetId
    }

    mutating func refusal(of formulas: [String]) -> ConditionalRuleKey.Refusal? {
        var isUnclear = false
        for formula in formulas {
            switch verdict(onText: formula, depth: 0) {
            case .random: return .randomFunction
            case .unclear: isUnclear = true
            case .clear: break
            }
        }
        return isUnclear ? .unreadableFormula : nil
    }

    private mutating func verdict(onText formula: String, depth: Int) -> Verdict {
        let bytes = Array(formula.utf8)
        var result = Verdict.clear
        var quotes = 0
        var previous: UInt8?  // the last byte before the token, blanks left out
        for token in FormulaLexer.tokens(of: formula) where token.kind != .whitespace {
            let text = bytes[token.range]
            switch token.kind {
            case .other: result = .unclear
            case .syntax where text.elementsEqual([UInt8(ascii: "\"")]): quotes += 1
            case .function, .definedName:
                let name = String(decoding: text, as: UTF8.self)
                if Self.isRandom(name) { return .random }
                // a name of another sheet or workbook
                if previous == UInt8(ascii: "!") {
                    result = .unclear
                    break
                }
                switch verdict(onName: name, isCall: token.kind == .function, depth: depth) {
                case .random: return .random
                case .unclear: result = .unclear
                case .clear: break
                }
            default: break
            }
            previous = text.last
        }
        return quotes.isMultiple(of: 2) ? result : .unclear
    }

    /// The name as the sheet sees it, and the one of the workbook behind it: which of the two a name inside another
    /// name means is not certain.
    private mutating func verdict(onName text: String, isCall: Bool, depth: Int) -> Verdict {
        var found = false
        var result = Verdict.clear
        let scopes = localSheetId == nil ? [nil] : [localSheetId, nil]
        for scope in scopes {
            switch names.lookup(text, localSheetId: scope) {
            case .missing: continue
            case .ambiguous: result = .unclear
            case .found(let body):
                switch follow(Name(text: WorkbookNames.folded(text), localSheetId: scope), body, depth: depth) {
                case .random: return .random
                case .unclear: result = .unclear
                case .clear: break
                }
            }
            found = true
        }
        // a call of a name nobody defined is a call of a function; a sheet out of order may define any name
        if !found { return isCall ? .clear : .unclear }
        return localSheetId == nil ? .unclear : result
    }

    private mutating func follow(_ name: Name, _ body: String, depth: Int) -> Verdict {
        if let verdict = known[name] { return verdict }
        // `EVALUATE` may work out any text
        guard depth < Self.maxDepth, !names.usesXLM else { return .unclear }
        known[name] = .unclear  // for a name that leads back to itself
        let verdict = verdict(onText: body, depth: depth + 1)
        known[name] = verdict
        return verdict
    }

    /// As in `ConditionalRuleKeyMaker`: whatever stands before the last dot.
    private static func isRandom(_ name: String) -> Bool {
        let plain = name.split(separator: ".", omittingEmptySubsequences: false).last ?? ""
        return ["RAND", "RANDBETWEEN", "RANDARRAY"].contains(plain.uppercased())
    }
}
