import XLCore
import XLPackage

/// A-08: which formulas are broken and which depend on other workbooks (card A-08). Reads only; the sheets are those
/// `SheetScanner` has read. A finding follows from the text of a formula, an error in a saved value is told apart.
public struct FormulaAnalyzer: Analyzer {
    public let id = ModuleID(rawValue: "A-08")

    public init() {}

    public func analyze(
        _ package: any ReadOnlyPackage, context: AnalysisContext
    ) async throws -> AnalyzerOutput<FormulaReport> {
        var run = FormulaRun(context: context)
        return try await run.output(package)
    }
}

private struct FormulaRun {
    let context: AnalysisContext
    private var report = FormulaReport()
    private var findings: [Finding] = []
    private let factory = FindingFactory(module: ModuleID(rawValue: "A-08"))

    init(context: AnalysisContext) { self.context = context }

    mutating func output(_ package: any ReadOnlyPackage) async throws -> AnalyzerOutput<FormulaReport> {
        guard context.format.kind != .xlsb else {
            report.unavailable = .binaryWorkbook
            return AnalyzerOutput(report: report, findings: [factory.finding("binaryWorkbook", .info)])
        }
        let context = context
        let search = try await FormulaSearch.load(from: package, context: context)
        if let failure = search.failure, let main = context.format.mainPart {
            unreadable(main, failure.unavailableReason)
        }

        var seen: Set<PartName> = []
        let entries = context.sheets.entries.filter { entry in
            guard entry.kind == .worksheet, let part = entry.part else { return false }
            return seen.insert(part).inserted
        }
        let reads = try await forEachPart(
            entries.compactMap(\.part), width: context.limits.maxConcurrentPartReads
        ) { part -> Result<SheetFormulaFacts?, PartReadError> in
            do {
                return .success(try await SheetScanner.scan(part, of: package, context: context).formulas)
            } catch let error as PartReadError {
                if case .io = error { throw error }
                return .failure(error)
            } catch is AnalysisMemoError {
                return .success(nil)  // the memo is asked below
            }
        }
        // which sheet met the limit depends on the order of the reads, so nothing of the sheets is told then
        if await context.memo.isLimitExceeded {
            report = FormulaReport()
            report.unavailable = .limitExceeded
            return AnalyzerOutput(report: report, findings: [factory.finding("limitExceeded", .info)])
        }
        var links: [UInt32: Int] = [:]
        for (entry, read) in zip(entries, reads) {
            guard let part = entry.part else { continue }
            switch read {
            case .success(let facts?):
                add(facts, entry, part)
                links.merge(facts.links, uniquingKeysWith: +)
            case .success(nil): unreadable(part, .malformed)
            case .failure(let error): unreadable(part, error.unavailableReason)
            }
        }
        report.links = links.sorted { $0.key < $1.key }.map { LinkFormulas(number: $0.key, cells: $0.value) }
        if report.withoutValue > 0 {
            findings.append(factory.finding("noSavedValues", .info, arguments: [.integer(Int64(report.withoutValue))]))
        }
        addNames(search.lostNames)
        addPlaces(zip(entries, reads).map { ($0, (try? $1.get())?.places) }, try await others(package))
        return AnalyzerOutput(report: report, findings: findings)
    }

    // MARK: cells

    private mutating func add(_ facts: SheetFormulaFacts, _ entry: SheetEntry, _ part: PartName) {
        report.formulas += facts.formulas
        report.withoutValue += facts.withoutValue
        let kinds = FormulaKind.allCases.compactMap { kind in
            facts.kinds[kind].map { FormulaCells(kind: kind, count: $0.count, first: $0.first.map(\.text)) }
        }
        let saved = CellError.allCases.compactMap { error in
            facts.saved[error].map {
                SavedErrorCells(
                    error: error, own: $0.own, computed: $0.computed.count, first: $0.all.first.map(\.text))
            }
        }
        if !kinds.isEmpty || !saved.isEmpty || facts.withoutValue > 0 {
            report.sheets.append(
                SheetFormulas(
                    part: part, name: entry.name, formulas: facts.formulas, withoutValue: facts.withoutValue,
                    kinds: kinds, saved: saved))
        }

        let name = name(of: entry, part)
        func add(_ code: String, _ severity: Severity, _ hits: CellHits?) {
            guard let hits else { return }
            findings.append(
                factory.finding(
                    code, severity, arguments: [name, .integer(Int64(hits.count)), Self.addresses(hits.first)],
                    subjects: [.sheet(.part(part))]))
        }
        add("lostLinks", .warning, facts.kinds[.lostLink])
        add("lostColumns", .warning, facts.kinds[.lostColumn])
        add("brokenReferences", .warning, facts.kinds[.brokenRef])
        add("brokenNames", .warning, facts.kinds[.brokenName])
        add("errorConstants", .info, facts.kinds[.errorConstant])
        add("unchecked", .info, facts.kinds[.unchecked])
        if facts.external.count > 0 { add("externalFormulas", .info, facts.external) }
        for isLoss in [true, false] { addErrors(facts, isLoss, name, part) }
    }

    /// The errors that came from other cells: those of broken formulas are in their own findings.
    private mutating func addErrors(
        _ facts: SheetFormulaFacts, _ isLoss: Bool, _ name: TextArgument, _ part: PartName
    ) {
        let found = CellError.allCases.compactMap { error -> (error: CellError, hits: CellHits)? in
            guard error.isLoss == isLoss, let hits = facts.saved[error]?.computed, hits.count > 0 else { return nil }
            return (error, hits)
        }
        guard !found.isEmpty else { return }
        // each list is in the order of the file, by rows
        let first = found.flatMap(\.hits.first).sorted { ($0.row, $0.column) < ($1.row, $1.column) }
        findings.append(
            factory.finding(
                "savedErrors", isLoss ? .warning : .info,
                arguments: [
                    name, .integer(Int64(found.reduce(0) { $0 + $1.hits.count })),
                    .literal(found.map(\.error.rawValue).joined(separator: ", ")),
                    Self.addresses(Array(first.prefix(CellHits.kept))),
                ], subjects: [.sheet(.part(part))]))
    }

    private static func addresses(_ cells: [XMLCellAddress]) -> TextArgument {
        .literal(cells.map(\.text).joined(separator: ", "))
    }

    private func name(of entry: SheetEntry?, _ part: PartName) -> TextArgument {
        if case .value(let value) = entry?.name { .sensitive(value) } else { .part(part) }
    }

    private mutating func unreadable(_ part: PartName, _ reason: UnavailableReason) {
        guard !report.unreadable.contains(part) else { return }
        report.unreadable.append(part)
        findings.append(
            factory.finding(
                "partUnreadable", .info, arguments: [.part(part), .literal(reason.rawValue)], subjects: [.part(part)]))
    }

    // MARK: outside the cells

    /// The same problems as in the cells, so the same codes; a name belongs to no sheet.
    private mutating func addNames(_ lost: LostNames) {
        func add(_ kind: FormulaKind, _ code: String, _ text: String, _ count: Int) {
            guard count > 0 else { return }
            report.places.append(PlaceFormulas(place: .name, sheet: nil, kind: kind, count: count))
            findings.append(
                Finding(
                    code: FindingCode(rawValue: "A-08.\(code)"), severity: .warning,
                    message: LocalizedText(key: "finding.A-08.\(text)", arguments: [.integer(Int64(count))]),
                    subjects: context.format.mainPart.map { [.part($0)] } ?? []))
        }
        add(.lostLink, "lostLinks", "lostLinksInNames", lost.links)
        add(.lostColumn, "lostColumns", "lostColumnsInNames", lost.columns)
    }

    private mutating func others(_ package: any ReadOnlyPackage) async throws -> [PartFormulas] {
        let parts = try await PlaceScanner.load(from: package, context: context)
        for part in parts where part.facts == nil { unreadable(part.part, .malformed) }
        return parts
    }

    /// A finding for every sheet and place: the parts of one sheet are one line.
    private mutating func addPlaces(_ sheets: [(entry: SheetEntry, places: PlaceFacts?)], _ parts: [PartFormulas]) {
        struct Owner {
            let sheet: SheetEntry?
            let part: PartName
            var counts: [FormulaPlace: [FormulaKind: Int]]
            var brokenExtendedRules: Int
        }
        let entries = context.sheets.entriesByPart
        var owners: [Owner] = []
        var indexes: [PartName: Int] = [:]
        for (entry, places) in sheets {
            guard let part = entry.part, let places else { continue }
            if indexes[part] == nil { indexes[part] = owners.count }
            owners.append(
                Owner(
                    sheet: entry, part: part, counts: places.counts, brokenExtendedRules: places.brokenExtendedRules))
        }
        for part in parts {
            guard let facts = part.facts else { continue }
            var sheet: SheetEntry?
            if case .sheet(let owner) = context.ownership.owner(of: part.part) {
                sheet = entries[owner]
            }
            let key = sheet?.part ?? part.part
            if let index = indexes[key] {
                owners[index].counts.merge(facts.counts) { $0.merging($1, uniquingKeysWith: +) }
            } else {
                indexes[key] = owners.count
                owners.append(Owner(sheet: sheet, part: key, counts: facts.counts, brokenExtendedRules: 0))
            }
        }
        for owner in owners {
            for place in FormulaPlace.allCases {
                guard let kinds = owner.counts[place] else { continue }
                for kind in FormulaKind.allCases {
                    guard let count = kinds[kind] else { continue }
                    report.places.append(
                        PlaceFormulas(place: place, sheet: owner.sheet?.part, kind: kind, count: count))
                }
                func add(_ code: String, _ severity: Severity, _ count: Int) {
                    guard count > 0 else { return }
                    findings.append(
                        factory.finding(
                            code, severity,
                            arguments: [
                                name(of: owner.sheet, owner.part), .literal(place.rawValue), .integer(Int64(count)),
                            ], subjects: [owner.sheet == nil ? .part(owner.part) : .sheet(.part(owner.part))]))
                }
                // `RANGE-003.brokenReferences` has told of the rules of the main list
                let lost = place == .rule ? owner.brokenExtendedRules : kinds[.brokenRef] ?? 0
                let broken = lost + (kinds[.brokenName] ?? 0) + (kinds[.lostLink] ?? 0) + (kinds[.lostColumn] ?? 0)
                add("brokenPlaces", .warning, broken)
                add("uncheckedPlaces", .info, kinds[.unchecked] ?? 0)
            }
        }
    }
}
