import XLCore
import XLPackage

/// GSHEET-001: what Excel does not understand in a workbook that came from Google Sheets. Reads only, and reads nothing
/// a second time: the formulas were judged together with those of A-08. Of a workbook without the marks of Google it
/// says nothing but the functions that Excel itself has marked as unknown.
public struct GoogleSheetsAnalyzer: Analyzer {
    public let id = ModuleID(rawValue: "GSHEET-001")

    public init() {}

    public func analyze(
        _ package: any ReadOnlyPackage, context: AnalysisContext
    ) async throws -> AnalyzerOutput<GoogleSheetsReport> {
        var run = GoogleRun(context: context)
        return try await run.output(package)
    }
}

private struct GoogleRun {
    let context: AnalysisContext
    private var report = GoogleSheetsReport()
    private var findings: [Finding] = []
    private let factory = FindingFactory(module: ModuleID(rawValue: "GSHEET-001"))

    init(context: AnalysisContext) { self.context = context }

    mutating func output(_ package: any ReadOnlyPackage) async throws -> AnalyzerOutput<GoogleSheetsReport> {
        guard context.format.kind != .xlsb else {
            report.unavailable = .binaryWorkbook
            return AnalyzerOutput(report: report, findings: [])
        }
        let context = context
        let isExport = try await FormulaSearch.load(from: package, context: context).isGoogleExport
        var seen: Set<PartName> = []
        let entries = context.sheets.entries.filter { entry in
            guard entry.kind == .worksheet, let part = entry.part else { return false }
            return seen.insert(part).inserted
        }
        // a part that cannot be read is told of by A-08
        let reads = try await forEachPart(
            entries.compactMap(\.part), width: context.limits.maxConcurrentPartReads
        ) { part -> SheetFormulaFacts? in
            do {
                return try await SheetScanner.scan(part, of: package, context: context).formulas
            } catch let error as PartReadError {
                if case .io = error { throw error }
                return nil
            } catch is AnalysisMemoError {
                return nil
            }
        }
        let others = try await PlaceScanner.load(from: package, context: context)
        if await context.memo.isLimitExceeded {
            report.unavailable = .limitExceeded
            return AnalyzerOutput(report: report, findings: [])
        }

        var frozen: [String: Int] = [:]
        var unknown: [String: Int] = [:]
        var isChecked = true
        for (entry, facts) in zip(entries, reads) {
            if let facts, facts.kinds[.unchecked] != nil || facts.places.hasUnchecked { isChecked = false }
            guard let part = entry.part, let google = facts?.google else { continue }
            add(google, entry, part)
            for (kind, functions) in google.functions {
                if kind == .frozen {
                    frozen.merge(functions, uniquingKeysWith: +)
                } else {
                    unknown.merge(functions, uniquingKeysWith: +)
                }
            }
            if let places = facts?.places { add(places, entry, part) }
        }
        let byPart = context.sheets.entriesByPart
        for other in others {
            guard let places = other.facts else { continue }
            if places.hasUnchecked { isChecked = false }
            var sheet: SheetEntry?
            if case .sheet(let owner) = context.ownership.owner(of: other.part) {
                sheet = byPart[owner]
            }
            add(places, sheet, sheet?.part ?? other.part)
        }
        report.frozenFunctions = Self.ordered(frozen)
        report.unknownFunctions = Self.ordered(unknown)
        addOrigin(isExport, isChecked)
        return AnalyzerOutput(report: report, findings: findings)
    }

    private static func ordered(_ functions: [String: Int]) -> [GoogleFunction] {
        functions.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.map {
            GoogleFunction(name: $0.key, cells: $0.value)
        }
    }

    private mutating func addOrigin(_ isExport: Bool, _ isChecked: Bool) {
        let isFrozen = report.total(.frozen).cells + report.total(.frozenRest).cells > 0
        report.origin = isExport ? .export : isFrozen ? .trace : nil
        guard let origin = report.origin else { return }
        // A-08 tells of the formulas that were not judged
        let isClean = findings.isEmpty && isChecked
        findings.append(finding("origin", isClean ? "originClean" : "origin", .info, [.literal(origin.rawValue)], []))
    }

    // MARK: cells

    private mutating func add(_ google: SheetGoogleFacts, _ entry: SheetEntry, _ part: PartName) {
        guard !google.kinds.isEmpty else { return }
        report.sheets.append(
            SheetGoogleForms(
                part: part, name: entry.name,
                kinds: GoogleKind.allCases.compactMap { kind in
                    google.kinds[kind].map { GoogleCells(kind: kind, count: $0.count, first: $0.first.map(\.text)) }
                }, frozenErrors: google.frozenErrors.count))

        let name = name(of: entry, part)
        func count(_ kind: GoogleKind) -> Int { google.kinds[kind]?.count ?? 0 }
        func integer(_ value: Int) -> TextArgument { .integer(Int64(value)) }
        func functions(_ kinds: [GoogleKind]) -> TextArgument {
            Self.functions(kinds.reduce(into: Set()) { $0.formUnion((google.functions[$1] ?? [:]).keys) })
        }
        func add(_ code: String, _ severity: Severity, _ hits: CellHits, _ arguments: [TextArgument]) {
            guard hits.count > 0 else { return }
            let addresses = TextArgument.literal(hits.first.map(\.text).joined(separator: ", "))
            findings.append(
                finding(
                    code, code, severity, [name, integer(hits.count)] + arguments + [addresses], [.sheet(.part(part))]))
        }
        let reasons = GoogleKind.allCases.filter { count($0) > 0 && GoogleMarks.wontOpen.contains(GoogleMarks($0)) }
        add(
            "mayNotOpen", .warning, google.wontOpen,
            [.literal(reasons.map(\.rawValue).joined(separator: ", "))])
        add("unknownFunctions", .warning, google.kinds[.noPrefix] ?? CellHits(), [functions([.noPrefix])])
        if let hits = google.kinds[.googleOnly] {
            findings.append(
                finding(
                    "unknownFunctions", "googleFunctions", .warning,
                    [
                        name, integer(hits.count), functions([.googleOnly]),
                        .literal(hits.first.map(\.text).joined(separator: ", ")),
                    ], [.sheet(.part(part))]))
        }
        // the rest of a result without its formula: the formula was deleted, or stands on a damaged sheet
        let frozen = google.kinds[.frozen] ?? google.kinds[.frozenRest] ?? CellHits()
        add(
            "frozenFormulas", .warning, frozen,
            [integer(google.kinds[.frozen] == nil ? 0 : count(.frozenRest)), functions([.frozen])])
        add("frozenErrors", .warning, google.frozenErrors, [])
        add(
            "textFormats", .info, google.textFormats,
            [integer(count(.textSilent)), integer(count(.textLetters)), integer(count(.textError))])
        add("unknownSaved", .warning, google.kinds[.unknownSaved] ?? CellHits(), [functions([.unknownSaved])])
    }

    private static func functions(_ names: Set<String>) -> TextArgument {
        // `other` comes last
        let known = names.subtracting([GoogleForms.otherFunction]).sorted()
        let all = known + (names.count > known.count || names.isEmpty ? [GoogleForms.otherFunction] : [])
        return .literal(all.joined(separator: ", "))
    }

    private func name(of entry: SheetEntry?, _ part: PartName) -> TextArgument {
        if case .value(let value) = entry?.name { .sensitive(value) } else { .part(part) }
    }

    /// `code` is the kind of problem, `text` the wording: two wordings of one problem are one line of the report.
    private func finding(
        _ code: String, _ text: String, _ severity: Severity, _ arguments: [TextArgument], _ subjects: [ObjectRef]
    ) -> Finding {
        Finding(
            code: FindingCode(rawValue: "GSHEET-001.\(code)"), severity: severity,
            message: LocalizedText(key: "finding.GSHEET-001.\(text)", arguments: arguments), subjects: subjects)
    }

    // MARK: outside the cells

    private mutating func add(_ places: PlaceFacts, _ sheet: SheetEntry?, _ part: PartName) {
        // `SORT` in a rule was checked in Excel (24.12.2026), `FILTER` and the other places follow it. A chart does not:
        // it opens with its saved values. Of the parameters only cells were checked
        let parameters: [GoogleKind] = [.parameterName, .parameterNoPrefix]
        for place in FormulaPlace.allCases {
            guard let kinds = places.google[place] else { continue }
            for kind in GoogleKind.allCases {
                guard let count = kinds[kind] else { continue }
                report.places.append(PlaceGoogleForms(place: place, sheet: sheet?.part, kind: kind, count: count))
            }
            func add(_ code: String, _ text: String, _ kinds: [GoogleKind], _ what: TextArgument) {
                let count = kinds.reduce(0) { $0 + (places.google[place]?[$1] ?? 0) }
                guard count > 0 else { return }
                findings.append(
                    finding(
                        code, text, .warning,
                        [name(of: sheet, part), .literal(place.rawValue), .integer(Int64(count)), what],
                        [sheet == nil ? .part(part) : .sheet(.part(part))]))
            }
            let refused: [GoogleKind] = place == .chart ? [] : [.xlwsNoPrefix]
            let unknown =
                (place == .chart ? [.xlwsNoPrefix] : []) + parameters + [.noPrefix, .googleOnly, .unknownSaved]
            add(
                "mayNotOpen", "mayNotOpenInPlaces", refused,
                .literal(refused.map(\.rawValue).joined(separator: ", ")))
            add(
                "unknownFunctions", "unknownInPlaces", unknown,
                Self.functions(
                    unknown.reduce(into: Set()) { $0.formUnion(places.googleFunctions[place]?[$1] ?? []) }))
        }
    }
}
