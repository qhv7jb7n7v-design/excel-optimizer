/// A-02: sheets, styles, names, macros and objects of a workbook. Reads only (НФТ-3); a part that cannot
/// be read makes its fields unavailable and adds `partUnreadable`.
public struct StructureAnalyzer: Analyzer {
    public let id = ModuleID(rawValue: "A-02")

    public init() {}

    public func analyze(
        _ package: any ReadOnlyPackage, context: AnalysisContext
    ) async throws -> AnalyzerOutput<WorkbookStructure> {
        var run = StructureRun(reads: StructureReads(package: package, context: context))
        let report = try await run.report()
        return AnalyzerOutput(report: report, findings: try run.findings(for: report))
    }
}

/// One run. The workbook part comes first: the sheet list findings and the caches depend on it.
struct StructureRun {
    var reads: StructureReads
    let binary: Bool
    let main: PartName?

    var workbook = WorkbookScanner.Content()
    /// Why the main part gave nothing: its own error, or the one that left the sheets without a list.
    var workbookFailure: UnavailableReason?
    var sheetNotes: [(name: String, sheet: Int)] = []
    var unlisted: [Relationship] = []
    var unusedCaches: [PartName] = []

    init(reads: StructureReads) {
        self.reads = reads
        binary = reads.context.format.kind == .xlsb
        main = reads.context.format.mainPart
    }

    var context: AnalysisContext { reads.context }
    var limits: ReadLimits { context.limits }

    mutating func report() async throws -> WorkbookStructure {
        try await readWorkbook()
        try matchSheetRelationships()
        let sheets = try await sheets()
        let styles = try await styles()
        let pivotCaches = try await pivotCaches(sheets)
        let externalLinks = try await externalLinks()
        let macros = try await macros()
        let connections = try await connectionCount()
        let sharedStrings = try await sharedStrings()
        let persons = try await personCount()

        let workbookCodeName: Observed<SensitiveText> =
            unreadableWorkbook.map { .unavailable($0) }
            ?? workbook.codeName.map { .value(SensitiveText(value: $0, sensitivity: .userName)) } ?? .absent
        let definedNames: Observed<DefinedNameCounts> =
            unreadableWorkbook.map { .unavailable($0) } ?? .value(workbook.definedNames)
        return WorkbookStructure(
            isPackageLevelOnly: binary, workbookCodeName: workbookCodeName, sheets: sheets,
            sheetOrderKnown: context.sheets.orderKnown, styles: styles, definedNames: definedNames,
            macros: macros, pivotCaches: pivotCaches, externalLinks: externalLinks,
            slicerCacheCount: mainTargets("ms:slicerCache").count,
            timelineCacheCount: mainTargets("ms:timelineCache", "ms:TimelineCache").count,
            connectionCount: connections, sharedStrings: sharedStrings, personCount: persons)
    }

    /// Fields of the main part that this run cannot give: .xlsb is not parsed at level A.
    var unreadableWorkbook: UnavailableReason? {
        binary ? .binaryPart : workbookFailure
    }

    func mainTargets(_ kinds: String...) -> [PartName] {
        guard let main else { return [] }
        return Set(kinds.flatMap { reads.targets(of: main, $0) }).sorted()
    }

    /// The part a relationship of the main part points at, nil if missing, external or ambiguous.
    func mainPart(of relationshipId: String) -> PartName? {
        guard case .part(let part) = context.graph.relationship(from: main, id: relationshipId)?.target else {
            return nil
        }
        return part
    }

    private mutating func readWorkbook() async throws {
        if context.sheets.source == .partNamesOnly, let entry = context.sheets.entries.first,
            case .unavailable(let reason) = entry.name
        {
            workbookFailure = reason
        }
        guard !binary, let main else { return }
        let sheetCount = context.sheets.entries.count
        let outcome = try await reads.read([main]) { stream, limits in
            try WorkbookScanner.scan(stream, sheetCount: sheetCount, limits: limits)
        }[main]
        if let content = outcome?.value { workbook = content }
        if let failure = outcome?.failure { workbookFailure = failure }
    }
}
