import XLCore
import XLPackage

/// A-05: what lies past the data of every worksheet, and which rules of conditional formatting repeat each other
/// (design 3.2, sections 3 and 3.5). Reads only; what it reads stays in `context.memo` for the optimizers.
///
/// A sheet that cannot be read is reported as not checked, never as clean.
public struct RangeAnalyzer: Analyzer {
    public let id = ModuleID(rawValue: "A-05")

    public init() {}

    public func analyze(
        _ package: any ReadOnlyPackage, context: AnalysisContext
    ) async throws -> AnalyzerOutput<RangeReport> {
        var run = RangeRun(package: package, context: context)
        return try await run.output()
    }
}

/// Pass 0 and pass 1 of one worksheet.
private struct SheetRead: Sendable {
    var scan: SheetScan?
    var related: KeepAreas?
    var failure: PartReadError?
}

private struct RangeRun {
    let package: any ReadOnlyPackage
    let context: AnalysisContext
    private var findings: [Finding] = []
    /// One for all sheets, as in `RuleMergeOptimizer`.
    private var comparisons = WorkBudget(RuleMerger.workLimit)
    private let factory = FindingFactory(module: ModuleID(rawValue: "A-05"))
    private let cellRules = FindingFactory(module: ModuleID(rawValue: "RANGE-001"))
    private let lineRules = FindingFactory(module: ModuleID(rawValue: "RANGE-002"))
    private let formatRules = FindingFactory(module: ModuleID(rawValue: "RANGE-003"))

    init(package: any ReadOnlyPackage, context: AnalysisContext) {
        self.package = package
        self.context = context
    }

    mutating func output() async throws -> AnalyzerOutput<RangeReport> {
        let entries = worksheets()
        if context.format.kind == .xlsb {
            findings.append(cellRules.finding("binaryWorkbook", .info))
            return output(entries.map { notChecked($0, .binaryPart) })
        }
        guard !entries.isEmpty else { return AnalyzerOutput(report: RangeReport(), findings: []) }
        let maker = try await ruleKeys()
        let reads = try await read(entries.compactMap(\.part))
        guard case .read(let names) = try await workbookNames() else { return overLimit(entries) }
        // which read met the limit depends on their order, so nothing of the sheets is reported then
        if await context.memo.isLimitExceeded { return overLimit(entries) }

        var sheets: [RangeSheet] = []
        for (entry, read) in zip(entries, reads) {
            try Task.checkCancellation()
            sheets.append(try sheet(entry, read, maker, names))
        }
        var block: RangeFormatBlock?
        if sheets.contains(where: { $0.tail.map(Self.hasSomething) ?? false }) {
            // last: it asks for the limits after all other reads
            let references = try await FormatReferenceResolver.load(from: package, context: context)
            if case .blocked(let found) = references {
                guard let reason = Self.block(found.reason) else { return overLimit(entries) }
                block = reason
                findings.append(
                    cellRules.finding(
                        "formatDependentFormulas", .warning, subjects: found.sheet.map { [.sheet(.part($0))] } ?? []))
            }
        }
        return output(sheets, block: block)
    }

    private func output(_ sheets: [RangeSheet], block: RangeFormatBlock? = nil) -> AnalyzerOutput<RangeReport> {
        AnalyzerOutput(report: RangeReport(sheets: sheets, formatBlock: block), findings: findings)
    }

    private mutating func overLimit(_ entries: [SheetEntry]) -> AnalyzerOutput<RangeReport> {
        findings = [cellRules.finding("limitExceeded", .warning)]
        return output(entries.map { notChecked($0, .limitExceeded) })
    }

    /// The worksheets with a part, each part once.
    private func worksheets() -> [SheetEntry] {
        var seen: Set<PartName> = []
        return context.sheets.entries.filter { entry in
            guard entry.kind == .worksheet, let part = entry.part else { return false }
            return seen.insert(part).inserted
        }
    }

    private func notChecked(_ entry: SheetEntry, _ reason: RangeCheck) -> RangeSheet {
        RangeSheet(part: entry.part ?? PartName(rawValue: ""), name: entry.name, cells: reason, formatting: reason)
    }

    // MARK: reading

    /// nil: the styles cannot be read, so formats cannot be compared.
    private mutating func ruleKeys() async throws -> ConditionalRuleKeyMaker? {
        do {
            let styles = try await RangeStyles.load(from: package, context: context)
            return ConditionalRuleKeyMaker(formats: styles.formats)
        } catch let error as PartReadError {
            let main = context.graph.relationships(from: nil).first { $0.kind == .officeDocument }
            var part: PartName?
            if case .part(let workbook) = main?.target {
                part =
                    context.graph.relationships(from: workbook).lazy.compactMap { relationship in
                        guard relationship.kind.rawValue == "styles", case .part(let styles) = relationship.target
                        else { return nil }
                        return styles
                    }.first ?? workbook
            }
            if let part { findings.append(factory.partUnreadable(part, error)) }
            return nil
        } catch is AnalysisMemoError {
            return nil
        }
    }

    private enum Names {
        /// nil: the workbook part cannot be read, so no two rules are known to be equal.
        case read(WorkbookNames?)
        case limitExceeded
    }

    private func workbookNames() async throws -> Names {
        do {
            return .read(try await WorkbookNames.load(from: package, context: context))
        } catch PartReadError.limitExceeded(_) {
            return .limitExceeded
        } catch is PartReadError {
            return .read(nil)
        } catch is AnalysisMemoError {
            return .limitExceeded
        }
    }

    private func read(_ parts: [PartName]) async throws -> [SheetRead] {
        let package = package
        let context = context
        return try await forEachPart(parts, width: context.limits.maxConcurrentPartReads) { part in
            var read = SheetRead()
            do {
                read.scan = try await SheetScanner.scan(part, of: package, context: context)
                read.related = try await KeepAreas.load(sheet: part, from: package, context: context)
            } catch let error as PartReadError {
                read.failure = error
            } catch is AnalysisMemoError {
                // the caller asks the memo
            }
            return read
        }
    }

    // MARK: one sheet

    private mutating func sheet(
        _ entry: SheetEntry, _ read: SheetRead, _ maker: ConditionalRuleKeyMaker?, _ names: WorkbookNames?
    ) throws -> RangeSheet {
        guard let part = entry.part, let scan = read.scan, let related = read.related else {
            if let part = entry.part, let failure = read.failure {
                findings.append(factory.partUnreadable(part, failure))
            }
            return notChecked(entry, .unreadable)
        }
        let name: TextArgument = if case .value(let value) = entry.name { .sensitive(value) } else { .part(part) }
        let subjects: [ObjectRef] = [.sheet(.part(part))]

        let cells: RangeCheck =
            switch scan.refusal {
            case .encoding: .unsupportedEncoding
            case .offsets, .notWorksheet: .unexpectedMarkup
            case nil: scan.cellProblem == nil ? .checked : .unexpectedMarkup
            }
        if cells == .unsupportedEncoding {
            findings.append(cellRules.finding("unsupportedEncoding", .warning, arguments: [name], subjects: subjects))
        } else if cells != .checked {
            findings.append(cellRules.finding("unreadableSheet", .warning, arguments: [name], subjects: subjects))
        }
        let data = RangeSheet(
            part: part, name: entry.name, cells: cells,
            lastRow: cells == .checked ? scan.boundary.maxRow : nil,
            lastColumn: cells == .checked ? scan.boundary.maxColumn : nil, formatting: .checked)
        let tail = cells == .checked ? tail(of: scan, data.dataEnd, name, subjects) : nil

        let formatting: RangeCheck =
            if scan.refusal == .notWorksheet || scan.formats.problem != nil {
                .unexpectedMarkup
            } else if scan.refusal == .encoding {
                .unsupportedEncoding
            } else {
                .checked
            }
        if scan.formats.problem != nil {
            findings.append(
                formatRules.finding("unexpectedMarkup", .warning, arguments: [name], subjects: subjects))
        }
        let rules =
            formatting == .checked
            ? rules(
                of: scan.formats, repeated: try repeated(in: scan.formats, on: part, related, maker, names), name,
                subjects)
            : nil

        return RangeSheet(
            part: part, name: entry.name, cells: cells, lastRow: data.lastRow, lastColumn: data.lastColumn,
            tail: tail, formatting: formatting, rules: rules)
    }

    private static func hasSomething(_ tail: RangeTail) -> Bool {
        tail.emptyCells > 0 || tail.formattedRows > 0 || tail.formattedColumns > 0
    }

    private mutating func tail(
        of scan: SheetScan, _ last: String?, _ name: TextArgument, _ subjects: [ObjectRef]
    ) -> RangeTail {
        let boundary = scan.boundary
        let hasContent = boundary.maxRow > 0
        // a sheet without content is most likely a blank form: its formats are all it has (RANGE-002, 2.1)
        let tail = RangeTail(
            emptyCells: scan.tail.cells, emptyCellBytes: scan.tail.bytes ?? 0,
            formattedRows: hasContent ? scan.tail.styledRows : 0,
            formattedColumns: hasContent
                ? scan.columns.count { $0.style != nil && $0.first > boundary.maxColumn } : 0)
        if tail.emptyCells > 0 {
            let amounts: [TextArgument] = [.integer(tail.emptyCells), .byteCount(tail.emptyCellBytes)]
            if let last {
                findings.append(
                    cellRules.finding(
                        "tail", .info, arguments: [name] + amounts + [.literal(last)], subjects: subjects))
            } else {
                findings.append(
                    cellRules.finding("tailNoData", .info, arguments: [name] + amounts, subjects: subjects))
            }
        }
        if tail.formattedRows > 0 || tail.formattedColumns > 0 {
            findings.append(
                lineRules.finding(
                    "rowColumnStyles", .info,
                    arguments: [name, .integer(tail.formattedRows), .integer(Int64(tail.formattedColumns))],
                    subjects: subjects))
        }
        return tail
    }

    private mutating func rules(
        of formats: SheetFormats, repeated: Int?, _ name: TextArgument, _ subjects: [ObjectRef]
    ) -> RangeRules {
        let broken = formats.blocks.reduce(0) { sum, block in
            sum + block.rules.count { $0.formulas.contains(where: Self.hasBrokenReference) }
        }
        let rules = RangeRules(total: formats.ruleCount, repeated: repeated, brokenReferences: broken)
        if let repeated, repeated > 0 {
            findings.append(
                formatRules.finding(
                    "duplicateRules", .info,
                    arguments: [name, .integer(Int64(rules.total)), .integer(Int64(repeated))], subjects: subjects))
        }
        if broken > 0 {
            findings.append(
                formatRules.finding(
                    "brokenReferences", .info, arguments: [name, .integer(Int64(broken))], subjects: subjects))
        }
        return rules
    }

    /// Rules RANGE-003 would merge into another one: its own plan, made of what is already read. An equal rule that
    /// the order of the others keeps in place is not counted. nil: the styles or the names cannot be read, or there
    /// is too much to compare.
    private mutating func repeated(
        in formats: SheetFormats, on part: PartName, _ related: KeepAreas, _ maker: ConditionalRuleKeyMaker?,
        _ names: WorkbookNames?
    ) throws -> Int? {
        guard let maker, let names else { return nil }
        guard formats.ruleCount > 1 else { return 0 }
        let outcomes = RuleMergeOptimizer.outcomes(of: formats, on: part, related, maker, names: names)
        do {
            return try RuleMerger.plan(formats, outcomes, &comparisons).merged.count
        } catch is WorkBudget.Exceeded {
            return nil
        }
    }

    /// `#REF!` as a value of the formula, not as letters inside a string.
    private static func hasBrokenReference(_ formula: String) -> Bool {
        guard formula.utf8.contains(UInt8(ascii: "#")) else { return false }
        let bytes = Array(formula.utf8)
        return FormulaLexer.tokens(of: formula).contains { token in
            token.kind == .error && String(decoding: bytes[token.range], as: UTF8.self).uppercased() == "#REF!"
        }
    }

    /// nil: the limit, which is its own finding.
    private static func block(_ reason: FormatReferences.Reason) -> RangeFormatBlock? {
        switch reason {
        case .xlm: .xlm
        case .unresolvedReference: .unresolvedReference
        case .unreadableFormula: .unreadableFormula
        case .outsideCells: .outsideCells
        case .unreadablePart: .unreadablePart
        case .limitExceeded: nil
        }
    }
}
