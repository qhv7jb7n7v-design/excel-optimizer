import XLCore
import XLPackage

/// REPAIR-001: how to correct a workbook that Excel does not open (card REPAIR-001). It only proposes. The causes are
/// what the analyzers of the topic `opening` found; a workbook without a cause is not read once more. Each cause is
/// corrected in the one way the card names, or it is a leftover: nothing is guessed.
public struct RepairFixer: ContentFixer {
    public let id = ModuleID(rawValue: "REPAIR-001")
    public let mode = ContentMode.repair

    public init() {}

    public func propose(
        _ package: any ReadOnlyPackage, context: AnalysisContext, answers: ContentAnswers
    ) async throws -> ContentProposal {
        var run = RepairRun(package: package, context: context)
        return try await run.proposal(answers)
    }
}

/// What another module changes in the same copy.
struct RepairCompany {
    /// There will be a copy, whatever the repair finds.
    var hasFixes = false
    /// Some cell will have no formula any more.
    var losesFormula = false

    init() {}

    init(_ proposal: ContentProposal) {
        hasFixes = !proposal.fixes.isEmpty
        losesFormula = proposal.fixes.contains { $0.edits.contains(where: \.removesFormula) }
    }
}

/// One workbook. The order of the list: the package, names, styles, strings, then sheet by sheet.
struct RepairRun {
    let package: any ReadOnlyPackage
    /// With a sheet that was found again it is not the context of the caller.
    var context: AnalysisContext
    var found = RepairFound()
    var company = RepairCompany()
    /// Of everything the repair says is gone.
    private(set) var search: PackageSearch
    /// What the rules of A-09 found, by rule and part, as long as nobody took it.
    var causes: [Cause] = []
    /// Links to properties of the document that are not there; no edits: the link cannot be taken away, for a reason.
    var lostProperties: [(place: ContentPlace, edits: [ContentEdit]?, reason: ContentLeftover.Reason)] = []

    struct Cause {
        let rule: String
        let part: PartName
        let count: Int
        let first: [String]
    }

    init(package: any ReadOnlyPackage, context: AnalysisContext) {
        self.package = package
        self.context = context
        search = PackageSearch(package, context)
    }

    /// The rest of the diagnosis has to see a sheet that was found again: it may bring causes of its own.
    mutating func use(_ better: AnalysisContext) {
        context = better
        search = PackageSearch(package, better)
    }

    mutating func proposal(_ answers: ContentAnswers) async throws -> ContentProposal {
        try repairPackage()
        let report = try await OpeningAnalyzer().analyze(package, context: context).report
        causes = report.entries.map {
            Cause(rule: $0.rule.rawValue, part: $0.part, count: $0.count, first: $0.first)
        }
        // nothing can be repaired in a workbook without sheets, and there is no list to look through
        if let cause = causes.first(where: { $0.rule == OpeningRule.noSheets.rawValue }) {
            found.leave(.opening(cause.rule), .notSupported, [.part(cause.part)])
            return found.proposal()
        }
        // which sheet to show is for the owner to say; the same condition as in A-02
        let sheets = context.sheets.entries
        if !sheets.isEmpty, sheets.allSatisfy({ $0.state != .value(.visible) }), let main = context.format.mainPart,
            context.sheets.source != .partNamesOnly
        {
            found.leave(FindingCode(rawValue: "A-02.noVisibleSheet"), .notSupported, [.part(main)])
        }
        let others = try await otherCauses()
        try await repairNames(hasLostNames: others.hasLostNames)
        try await repairStyles()
        try repairStrings()
        try await repairSheets()
        try renameSheets(answers)
        for cause in causes {
            guard ["pivotHeader", "longPivotSource"].contains(cause.rule) else {
                leaveAll(cause)
                continue
            }
            found.leave(.opening(cause.rule), .notSupported, [try pivotPlace(of: cause.part)])
        }
        for cause in others.cells { found.leave(cause.code, .notSupported, places(cause.addresses, on: cause.part)) }
        repairLostProperties()
        try repairLinkIDs()
        try await leaveUnfit()
        // the diagnosis says of the copy that it cannot tell, and there would be none
        if report.isPartial, !found.drafts.isEmpty || company.hasFixes { try await leaveUnread() }
        try leaveUncertainChain()
        return found.proposal()
    }

    /// The parts nobody could look into: they may have a cause.
    private mutating func leaveUnread() async throws {
        let code = FindingCode.opening("damagedPart")
        let before = found.leftovers.count
        for part in try await PlaceScanner.load(from: package, context: context) where part.facts == nil {
            found.leave(code, .unreadable, [place(of: part.part)])
        }
        for part in Set(context.sheets.entries.filter { $0.kind == .worksheet }.compactMap(\.part)).sorted() {
            do {
                if try await SheetScanner.scan(part, of: package, context: context).opening != nil { continue }
            } catch let error as PartReadError {
                if case .io = error { throw error }
            } catch is AnalysisMemoError {
            }
            found.leave(code, .unreadable, [place(of: part)])
        }
        let isChainUnread = try await CalcChainOpening.load(from: package, context: context).isUnread
        // the core takes the chain away together with a formula
        let chain = context.format.mainPart.flatMap { context.graph.parts(of: $0, "calcChain").first }
        if isChainUnread, let chain, !losesFormula { found.leave(code, .unreadable, [.part(chain)]) }
        guard !isChainUnread, found.leftovers.count == before, let main = context.format.mainPart else { return }
        found.leave(code, .unreadable, [.part(main)])
    }

    /// The core takes the chain away together with a formula, but only a part that is a chain by every sign. Else it
    /// refuses the whole list, and a person would read of a bug.
    private mutating func leaveUncertainChain() throws {
        guard losesFormula else { return }
        let types = context.graph.contentTypes
        let chains = Set(
            context.graph.relationships.filter { $0.kind == .calcChain }.compactMap(\.target.partName)
                + context.index.parts.filter {
                    types.contentType(of: $0)?.lowercased() == DeletedPartCheck.calcChainType
                })
        for part in chains.sorted() where context.index.entry(for: part) != nil {
            let incoming = context.graph.incoming(to: part)
            guard
                try chains.count > 1 || incoming.isEmpty || incoming.contains(where: { $0.kind != .calcChain })
                    || !DeletedPartCheck.isCalcChain(part, package, context)
            else { continue }
            found.leave(.opening("calcChain"), .ambiguous, [.part(part)])
        }
    }

    private var losesFormula: Bool { found.losesFormula || company.losesFormula }

    // MARK: causes

    /// The causes of these rules in the part; from now on somebody answers for them.
    mutating func take(_ rules: Set<String>, of part: PartName) -> [String: Cause] {
        var taken: [String: Cause] = [:]
        causes.removeAll { cause in
            guard cause.part == part, rules.contains(cause.rule) else { return false }
            taken[cause.rule] = cause
            return true
        }
        return taken
    }

    func hasCauses(_ rules: Set<String>, of part: PartName) -> Bool {
        causes.contains { $0.part == part && rules.contains($0.rule) }
    }

    /// Whether the pass saw everything the rule had counted. A place that was not found again is a leftover: else a
    /// copy with a known cause in it would be offered.
    mutating func settle(_ taken: [String: Cause], seen: [String: Int]) {
        for (rule, cause) in taken.sorted(by: { $0.key < $1.key }) {
            // the rule counts cells and rows, the repair rows; one format of cells may name three lost lists
            let isLoose = rule == "cellOrder" || rule == "lostFormatPart"
            guard seen[rule, default: 0] < (isLoose ? 1 : cause.count) else { continue }
            found.leave(.opening(rule), .ambiguous, [place(of: cause.part)])
        }
    }

    mutating func leaveAll(_ cause: Cause, _ reason: ContentLeftover.Reason? = nil) {
        let reason = reason ?? (cause.rule == "damagedPart" ? .unreadable : .notSupported)
        // the rule names no sheets, only the workbook
        let long = cause.rule == "longSheetName" ? sheetsWithLongNames : []
        found.leave(.opening(cause.rule), reason, long.isEmpty ? places(cause.first, on: cause.part) : long)
    }

    /// Lost links and columns in formulas of cells, and formulas of Google Sheets that Excel does not read.
    private func otherCauses() async throws -> (
        cells: [(code: FindingCode, part: PartName, addresses: [String])], hasLostNames: Bool
    ) {
        let main = context.format.mainPart
        let findings =
            try await FormulaAnalyzer().analyze(package, context: context).findings
            + GoogleSheetsAnalyzer().analyze(package, context: context).findings
        var cells: [(code: FindingCode, part: PartName, addresses: [String])] = []
        var hasLostNames = false
        for finding in findings
        where ["A-08.lostLinks", "A-08.lostColumns", "GSHEET-001.mayNotOpen"].contains(finding.code.rawValue) {
            guard case .sheet(.part(let part)) = finding.subjects.first else {
                hasLostNames = main != nil
                continue
            }
            var addresses: [String] = []
            if case .literal(let text) = finding.message.arguments.last {
                addresses = text.split(separator: ", ").map(String.init)
            }
            cells.append((finding.code, part, addresses))
        }
        return (cells, hasLostNames)
    }

    // MARK: places

    var sheetsWithLongNames: [ContentPlace] {
        context.sheets.entries.compactMap { entry in
            guard case .value(let name) = entry.name, OpeningText.length(of: name.value) > SheetNameRule.maximumLength
            else { return nil }
            return place(of: entry)
        }
    }

    func place(of entry: SheetEntry) -> ContentPlace {
        let title: SensitiveText =
            if case .value(let name) = entry.name { name } else { .userName(entry.part?.rawValue ?? "") }
        return .sheet(entry.part.map { .part($0) } ?? .tabIndex(entry.index ?? 0), name: title)
    }

    func title(_ part: PartName) -> SensitiveText {
        if case .value(let name) = context.sheets.entries.first(where: { $0.part == part })?.name { return name }
        return SensitiveText(value: part.rawValue, sensitivity: .userName)
    }

    /// The sheet, if the part is one.
    func place(of part: PartName) -> ContentPlace {
        guard context.sheets.entries.contains(where: { $0.part == part }) else { return .part(part) }
        return .sheet(.part(part), name: title(part))
    }

    func place(_ area: CellArea, on sheet: PartName) -> ContentPlace {
        let count = (area.lastRow - area.firstRow + 1) * (area.lastColumn - area.firstColumn + 1)
        return .cells(sheet: .part(sheet), name: title(sheet), range: area, count: count)
    }

    func places(_ addresses: [String], on sheet: PartName) -> [ContentPlace] {
        let areas = addresses.compactMap(KeepAreas.area)
        return areas.isEmpty ? [place(of: sheet)] : areas.map { place($0, on: sheet) }
    }

    /// Reads a part for a repair. False: it cannot be read to its end, and the causes in it are leftovers.
    func read(_ part: PartName, _ pass: RepairPass) throws -> Bool {
        do {
            _ = try readXML(
                package.stream(part), vocabulary: pass.names.vocabulary, limits: context.limits, handler: pass)
            return true
        } catch let error as PartReadError {
            if case .io = error { throw error }
            return false
        }
    }
}

extension FindingCode {
    static func opening(_ rule: String) -> FindingCode { FindingCode(rawValue: "A-09.\(rule)") }
}
