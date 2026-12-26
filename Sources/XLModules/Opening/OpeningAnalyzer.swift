import XLCore
import XLPackage

/// A-09: what in the workbook may keep Excel from opening it (card A-09). Reads only. Every rule is one exact place of
/// the file that Excel was seen to refuse; there are no guesses. Nearly all of it is found on the way by the readings
/// the other analyzers need; of its own it reads the shared strings, the tables and the calculation chain.
public struct OpeningAnalyzer: Analyzer {
    public let id = ModuleID(rawValue: "A-09")

    public init() {}

    public func analyze(
        _ package: any ReadOnlyPackage, context: AnalysisContext
    ) async throws -> AnalyzerOutput<OpeningReport> {
        var run = OpeningRun(package: package, context: context)
        return try await run.output()
    }
}

private struct OpeningRun {
    /// What a damaged part is for the user: the end of the key of its message.
    enum Role: String {
        case workbook = ""
        case styles = "Styles"
        case strings = "Strings"
        /// These two are told with the sheet they belong to.
        case sheet = "Sheet"
        case table = "Table"
    }

    private struct SheetRead: Sendable {
        var facts: OpeningFacts?
        var tables = TableOpening()
        var failure: PartFailure?
    }

    let package: any ReadOnlyPackage
    let context: AnalysisContext
    private var report = OpeningReport()
    private var findings: [(rule: OpeningRule, finding: Finding)] = []
    private var damaged: Set<PartName> = []
    private let factory = FindingFactory(module: ModuleID(rawValue: "A-09"))

    init(package: any ReadOnlyPackage, context: AnalysisContext) {
        self.package = package
        self.context = context
    }

    mutating func output() async throws -> AnalyzerOutput<OpeningReport> {
        guard context.format.kind != .xlsb else {
            report.isPartial = true
            return AnalyzerOutput(report: report, findings: [])
        }
        try await names()
        try await styles()
        try await strings()
        try await sheets()
        if try await CalcChainOpening.load(from: package, context: context).isUnread { report.isPartial = true }
        try await parts()
        // what was added sheet by sheet and part by part goes by rules; the order within a rule stays
        report.entries = Self.byRule(report.entries, \.rule)
        return AnalyzerOutput(report: report, findings: Self.byRule(findings, \.rule).map(\.finding))
    }

    private static func byRule<Element>(_ list: [Element], _ rule: (Element) -> OpeningRule) -> [Element] {
        let groups = Dictionary(grouping: list, by: rule)
        return OpeningRule.allCases.flatMap { groups[$0] ?? [] }
    }

    // MARK: the workbook

    private mutating func names() async throws {
        guard let main = context.format.mainPart else { return }
        let long = context.sheets.entries.compactMap { entry -> String? in
            guard case .value(let name) = entry.name, OpeningText.length(of: name.value) > OpeningText.maxSheetName
            else { return nil }
            return name.value
        }
        if !long.isEmpty { add(.longSheetName, main, count: long.count, listed: long) }
        do {
            let found = try await WorkbookNames.load(from: package, context: context).opening
            for rule in OpeningRule.allCases {
                guard let hits = found.facts.hits[rule] else { continue }
                // the rules that formulas of cells have too are worded for names
                let isShared = [.badAddress, .argumentCount, .missingArgument].contains(rule)
                add(rule, main, count: hits.count, listed: found.names[rule] ?? [], form: isShared ? "InNames" : "")
            }
            if try SheetListOpening.isEmpty(in: package, main: main, context: context) {
                add(.noSheets, main, OpeningHits(count: 1), arguments: [])
            }
        } catch let error as PartReadError {
            try failed(PartFailure(part: main, error: error), .workbook)
        } catch is AnalysisMemoError {
            report.isPartial = true
        }
    }

    private mutating func styles() async throws {
        let found = try await StyleOpening.load(from: package, context: context)
        guard let part = found.part else { return }
        if let error = found.failure { return try failed(PartFailure(part: part, error: error), .styles) }
        for (rule, listed) in [
            (OpeningRule.numberFormat, found.formats), (.longFontName, found.fontNames), (.fontSize, found.fontSizes),
        ] {
            if let hits = found.facts.hits[rule] { add(rule, part, count: hits.count, listed: listed) }
        }
        if let hits = found.facts.hits[.elementOrder] {
            add(.elementOrder, part, hits, form: "InStyles", arguments: [.integer(Int64(hits.count))])
        }
        if let hits = found.facts.hits[.lostFormatPart] {
            add(.lostFormatPart, part, hits, arguments: [.integer(Int64(hits.count))])
        }
    }

    private mutating func strings() async throws {
        let found = try await StringOpening.load(from: package, context: context)
        guard let part = found.part else { return }
        if let error = found.failure { return try failed(PartFailure(part: part, error: error), .strings) }
        for rule in [OpeningRule.longText, .emptyRun] {
            guard let hits = found.facts.hits[rule] else { continue }
            add(rule, part, hits, arguments: [.integer(Int64(hits.count))])
        }
    }

    // MARK: sheets

    private mutating func sheets() async throws {
        var seen: Set<PartName> = []
        let entries = context.sheets.entries.filter { entry in
            guard entry.kind == .worksheet, let part = entry.part else { return false }
            return seen.insert(part).inserted
        }
        let (package, context) = (package, context)
        let reads = try await forEachPart(
            entries.compactMap(\.part), width: context.limits.maxConcurrentPartReads
        ) { part -> SheetRead in
            var read = SheetRead(tables: try await TableOpening.load(for: part, of: package, context: context))
            do {
                read.facts = try await SheetScanner.scan(part, of: package, context: context).opening
            } catch let error as PartReadError {
                if case .io = error { throw error }
                read.failure = PartFailure(part: part, error: error)
            } catch is AnalysisMemoError {
                // told as an incomplete check below
            }
            return read
        }
        for (entry, read) in zip(entries, reads) {
            guard let part = entry.part else { continue }
            if read.facts == nil { report.isPartial = true }
            if let failure = read.failure { try failed(failure, .sheet, entry) }
            for failure in read.tables.failures { try failed(failure, .table, entry) }
            var facts = read.facts ?? OpeningFacts()
            facts.merge(read.tables.facts)
            for rule in OpeningRule.allCases {
                if let hits = facts.hits[rule] { add(rule, part, hits, on: entry) }
            }
        }
    }

    // MARK: drawings and pivot caches

    private mutating func parts() async throws {
        let entries = context.sheets.entriesByPart
        let users = try pivotUsers()
        for found in try await PlaceScanner.load(from: package, context: context) {
            if found.facts == nil { report.isPartial = true }
            var owner = users[found.part]
            if case .sheet(let sheet) = context.ownership.owner(of: found.part) { owner = sheet }
            let sheet = owner.flatMap { entries[$0] }
            for rule in OpeningRule.allCases {
                guard let hits = found.opening.hits[rule] else { continue }
                if let sheet {
                    add(rule, found.part, hits, on: sheet)
                } else {
                    add(rule, found.part, hits, form: "InBook", arguments: [.integer(Int64(hits.count))])
                }
            }
        }
    }

    /// The first sheet that shows the data of a pivot cache: the cache itself belongs to the workbook.
    private func pivotUsers() throws -> [PartName: PartName] {
        var users: [PartName: PartName] = [:]
        // a pivot table that many sheets lead to is looked at once: the first sheet has its caches already
        var seen: Set<PartName> = []
        for sheet in context.sheets.entries.compactMap(\.part) where seen.insert(sheet).inserted {
            try Task.checkCancellation()
            for table in context.graph.parts(of: sheet, "pivotTable") where seen.insert(table).inserted {
                for cache in context.graph.parts(of: table, "pivotCacheDefinition") where users[cache] == nil {
                    users[cache] = sheet
                }
            }
        }
        return users
    }

    // MARK: findings

    /// A part that cannot be read. Only a broken one is a cause; the rest leaves the answer open.
    private mutating func failed(_ failure: PartFailure, _ role: Role, _ sheet: SheetEntry? = nil) throws {
        if case .io = failure.error { throw failure.error }
        report.isPartial = true
        guard failure.isDamage, damaged.insert(failure.part).inserted else { return }
        let isOfSheet = role == .sheet || role == .table
        add(
            .damagedPart, failure.part, OpeningHits(count: 1), form: role.rawValue,
            arguments: isOfSheet ? [title(sheet, failure.part)] : [], subject: isOfSheet ? sheet?.part : nil)
    }

    /// These name their places; one with a range nobody can read has none.
    private static let withPlaces: Set<OpeningRule> = [
        .missingRuleFormat, .argumentCount, .badAddress, .validationTable, .emptyRules, .validationLostSheet,
        .missingArgument, .tableName,
    ]

    /// A place on a sheet: its name, how many, and the first addresses.
    private mutating func add(_ rule: OpeningRule, _ part: PartName, _ hits: OpeningHits, on sheet: SheetEntry) {
        var arguments = [title(sheet, part), .integer(Int64(hits.count))]
        if !hits.first.isEmpty { arguments.append(.literal(hits.first.joined(separator: ", "))) }
        let hasNone = Self.withPlaces.contains(rule) && hits.first.isEmpty
        // the texts of `sharedStrings.xml` have no address
        let form = rule == .longText ? "OnSheet" : hasNone ? "NoPlace" : ""
        add(rule, part, hits, form: form, arguments: arguments, subject: sheet.part)
    }

    /// Something of the whole workbook that has names: how many, and the first of them.
    private mutating func add(
        _ rule: OpeningRule, _ part: PartName, count: Int, listed: [String], form: String = ""
    ) {
        let names = listed.prefix(OpeningHits.kept).map(XMLValues.clipped).joined(separator: "; ")
        var arguments: [TextArgument] = [.integer(Int64(count))]
        // sizes of fonts are numbers, and some have none
        if rule != .fontSize {
            arguments.append(.sensitive(SensitiveText(value: names, sensitivity: .userName)))
        } else if !names.isEmpty {
            arguments.append(.literal(names))
        }
        add(
            rule, part, OpeningHits(count: count), form: listed.isEmpty ? "NoPlace" : form, arguments: arguments)
    }

    private mutating func add(
        _ rule: OpeningRule, _ part: PartName, _ hits: OpeningHits, form: String = "", arguments: [TextArgument],
        subject: PartName? = nil
    ) {
        report.entries.append(OpeningReport.Entry(rule: rule, part: part, count: hits.count, first: hits.first))
        let finding = factory.finding(
            rule.rawValue, .warning, form: form, arguments: arguments,
            subjects: [subject.map { .sheet(.part($0)) } ?? .part(part)])
        findings.append((rule, finding))
    }

    private func title(_ sheet: SheetEntry?, _ part: PartName) -> TextArgument {
        if case .value(let name) = sheet?.name { .sensitive(name) } else { .part(part) }
    }
}
