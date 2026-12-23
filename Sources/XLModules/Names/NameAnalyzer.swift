// A-06 (defined names) and A-07 (external links): facts for the report, from the one reading of usage that
// NAME-001 and LINK-001 work from (`BookUse`). Reads only.

import XLCore
import XLPackage

public struct NameAnalyzer: Analyzer {
    public let id = ModuleID(rawValue: "A-06")

    public init() {}

    public func analyze(
        _ package: any ReadOnlyPackage, context: AnalysisContext
    ) async throws -> AnalyzerOutput<NameReport> {
        guard let use = try await BookUse.load(from: package, context: context) else {
            return AnalyzerOutput(report: NameReport(), findings: [])
        }
        let table = use.table
        // a table refused whole is empty, while the workbook has names
        let isRead = !use.obstacles.contains(.tooManyNames) || table.count > 0
        let total = isRead && !use.unreadable.contains(use.workbook) ? table.count : nil

        var broken = 0
        var external = 0
        var hidden = 0
        for name in 0..<table.count {
            switch table.listing(of: name) {
            case .broken: broken += 1
            case .external: external += 1
            case .ordinary, .hidden: break
            }
            if table.flags[name].contains(.hidden) { hidden += 1 }
        }

        var unused: [NameGroupCount] = []
        var kept: [KeptNames] = []
        var listed: [UnusedName] = []
        var unlisted = 0
        if let names = use.names {
            var first: [Int] = []
            var counts: [NameGroup: Int] = [:]
            for name in 0..<table.count where names.reasons[name] == nil {
                counts[table.listing(of: name), default: 0] += 1
                if first.count < NameReport.listLimit { first.append(name) } else { unlisted += 1 }
            }
            unused = NameGroup.allCases.map { NameGroupCount(group: ReportedGroup($0), count: counts[$0] ?? 0) }
            kept = NameUse.Reason.allCases.compactMap { reason in
                names.kept[reason].map { KeptNames(reason: Self.reason(reason), count: $0) }
            }
            listed = try list(first, table, use.workbook, package, context)
        }

        let report = NameReport(
            total: total, broken: broken, external: external, hidden: hidden, unused: unused, kept: kept,
            listed: listed, unlisted: unlisted, state: BookState(use, policy: context.policy))
        return AnalyzerOutput(report: report, findings: findings(report, use))
    }

    /// The table keeps no spellings, so those of the listed names are read from the part.
    private func list(
        _ indices: [Int], _ table: NameTable, _ workbook: PartName, _ package: any ReadOnlyPackage,
        _ context: AnalysisContext
    ) throws -> [UnusedName] {
        guard let last = indices.last else { return [] }
        let spellings = SpellingsHandler(Set(indices), last: last)
        _ = try readXML(
            package.stream(workbook), vocabulary: SpellingsHandler.vocabulary, limits: context.limits,
            handler: spellings)

        let sheets = context.sheets
        return indices.map { index in
            var sheet: SensitiveText?
            let scope = Int(table.scopes[index])
            if sheets.orderKnown, sheets.entries.indices.contains(scope),
                case .value(let title) = sheets.entries[scope].name
            {
                sheet = title
            }
            return UnusedName(
                name: SensitiveText(value: spellings.names[index] ?? "", sensitivity: .userName), sheet: sheet,
                group: ReportedGroup(table.listing(of: index)), isHidden: table.flags[index].contains(.hidden))
        }
    }

    /// Also speaks for the links: obstacles and warnings are those of the workbook.
    private func findings(_ report: NameReport, _ use: BookUse) -> [Finding] {
        let factory = FindingFactory(module: id)
        var findings: [Finding] = []
        let unused = report.unusedCount
        if unused > 0, let total = report.total {
            findings.append(
                factory.finding("unusedNames", .info, arguments: [.integer(Int64(unused)), .integer(Int64(total))]))
        }
        for obstacle in report.state.obstacles {
            // `unreadablePart` comes with its parts, and says which
            if obstacle == .unreadablePart {
                for part in report.state.unreadable {
                    findings.append(
                        factory.finding(obstacle.rawValue, .warning, arguments: [.part(part)], subjects: [.part(part)]))
                }
            } else {
                findings.append(factory.finding(obstacle.rawValue, .warning))
            }
        }
        if unused > 0 || use.linkCount > 0 {
            for warning in report.state.warnings {
                let severity: Severity = warning == .indirect || warning == .vbaUnreadable ? .warning : .info
                findings.append(factory.finding(warning.rawValue, severity))
            }
        }
        return findings
    }

    /// Spelled out, so that a new reason does not compile without its place in the report.
    private static func reason(_ reason: NameUse.Reason) -> NameKeepReason {
        switch reason {
        case .builtin: .builtin
        case .slicer: .slicer
        case .queryTable: .queryTable
        case .solver: .solver
        case .customView: .customView
        case .macro: .macro
        case .notOneWord: .notOneWord
        case .duplicate: .duplicate
        case .unreadableScope: .unreadableScope
        case .powerQueryList: .powerQueryList
        case .vbaUnreadable: .vbaUnreadable
        case .mentioned: .mentioned
        case .inQuery: .inQuery
        case .inMacro: .inMacro
        case .liveName: .liveName
        case .indirect: .indirect
        }
    }
}

/// The `name` attributes of some `definedName` elements, counted as `NameTable` counts them; stops at the last one.
/// Reading the table once more would cost as much as the first time.
private final class SpellingsHandler: XMLEventHandler {
    private static let definedName = XMLName(.spreadsheetML, "definedName")
    private static let name = XMLName(nil, "name")
    static let vocabulary = XMLVocabulary([definedName, name])

    private let wanted: Set<Int>
    private let last: Int
    private var index = 0
    private(set) var names: [Int: String] = [:]

    init(_ wanted: Set<Int>, last: Int) {
        self.wanted = wanted
        self.last = last
    }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        guard element.name != nil, element.name == Self.vocabulary.id(of: Self.definedName) else { return .proceed }
        defer { index += 1 }
        if wanted.contains(index) {
            names[index] = Self.vocabulary.id(of: Self.name).flatMap { element.attribute($0) }
        }
        return index == last ? .stop : .proceed
    }
}

public struct LinkAnalyzer: Analyzer {
    public let id = ModuleID(rawValue: "A-07")

    public init() {}

    public func analyze(
        _ package: any ReadOnlyPackage, context: AnalysisContext
    ) async throws -> AnalyzerOutput<LinkReport> {
        guard let use = try await BookUse.load(from: package, context: context) else {
            return AnalyzerOutput(report: LinkReport(), findings: [])
        }
        let parts: [(part: PartName, number: Int?)]
        if let basis = use.basis {
            parts = basis.links.enumerated().map { ($0.element.part, $0.offset + 1) }
        } else {
            let listed = context.graph.relationships(from: use.workbook).compactMap { relationship -> PartName? in
                guard relationship.kind.rawValue == "externalLink", case .part(let part) = relationship.target
                else { return nil }
                return part
            }
            parts = Set(listed).sorted().map { ($0, nil) }
        }

        var outcome: BookOutcome?
        if let basis = use.basis, !basis.links.isEmpty { outcome = try Self.plan(basis) }
        let unused = Set(outcome?.removedLinks ?? [])
        let waiting = Set(outcome?.waitingLinks ?? [])
        let isRefused = outcome?.linkRefusal != nil

        var links: [LinkEntry] = []
        for (part, number) in parts.prefix(LinkReport.listLimit) {
            try Task.checkCancellation()
            var status: LinkStatus?
            if let number, outcome != nil, !isRefused {
                let number = UInt32(clamping: number)
                status = unused.contains(number) ? .unused : waiting.contains(number) ? .heldByNames : .used
            }
            links.append(
                LinkEntry(
                    number: number, part: part, bytes: bytes(of: part, context),
                    address: address(of: part, package, context), status: status))
        }

        func amount(_ numbers: Set<UInt32>) -> LinkAmount {
            LinkAmount(
                count: numbers.count,
                bytes: numbers.reduce(0) { $0 + bytes(of: parts[Int($1) - 1].part, context) })
        }
        let report = LinkReport(
            total: max(use.linkCount, parts.count), links: links, unlisted: parts.count - links.count,
            freeNow: use.basis == nil ? nil : amount(unused),
            freeAfterNames: use.basis == nil ? nil : amount(unused.union(waiting)), isRefused: isRefused,
            hasNames: use.table.count > 0, state: BookState(use, policy: context.policy))
        return AnalyzerOutput(report: report, findings: findings(report))
    }

    /// What LINK-001 alone would take, with every name staying: asked of the Planner, which the operation asks too
    /// (design 4.2, 3). What stands in the way of a copy is said apart, so the plan is made as if nothing did.
    private static func plan(_ basis: BookBasis) throws -> BookOutcome? {
        let open = FormatPolicy(
            verdict: .spreadsheet, canAnalyze: true, writeScope: .full, writeBlockers: [], writeConfirmations: [])
        let links = OptimizationOpportunity(
            id: OpportunityID(rawValue: "LINK-001"), risk: .medium, confirmations: [.externalLinkRemoval],
            changeSet: ChangeSet([], book: BookChange(basis: basis, part: .links)))
        return try Planner(policy: open, opportunities: [links]).plan(selection: [links.id]).book
    }

    private func bytes(of part: PartName, _ context: AnalysisContext) -> Int64 {
        (context.index.entry(for: part)?.compressedSize ?? 0)
            + (context.index.entry(for: part.relationshipsPart)?.compressedSize ?? 0)
    }

    /// The address as A-02 takes it: the one `externalBook/@r:id` names, else the `externalLinkPath` with the lowest
    /// number, else any.
    private func address(
        of part: PartName, _ package: any ReadOnlyPackage, _ context: AnalysisContext
    ) -> Observed<SensitiveText> {
        let external = context.graph.relationships(from: part).compactMap { relationship -> (Relationship, String)? in
            guard case .external(let address) = relationship.target else { return nil }
            return (relationship, address)
        }
        var named: String?
        do {
            named = try PartRootReaders.externalLink(package.stream(part), limits: context.limits).value.relationshipId
        } catch {
            // the part was judged by `BookUse`; without it the relationships still tell an address
        }
        let standard = external.filter { $0.0.kind.rawValue == "externalLinkPath" }
            .min { lhs, rhs in
                let (left, right) = (Array(lhs.0.id.utf8), Array(rhs.0.id.utf8))
                return left.count != right.count ? left.count < right.count : left.lexicographicallyPrecedes(right)
            }
        let chosen = named.flatMap { id in external.first { $0.0.id.utf8.elementsEqual(id.utf8) } }
        let target = chosen ?? standard ?? external.first
        return target.map { .value(SensitiveText(value: $0.1, sensitivity: .address)) } ?? .absent
    }

    private func findings(_ report: LinkReport) -> [Finding] {
        let factory = FindingFactory(module: id)
        var findings: [Finding] = []
        if let free = report.freeNow, free.count > 0 {
            findings.append(
                factory.finding(
                    "unusedLinks", .info,
                    arguments: [.integer(Int64(free.count)), .integer(Int64(report.total)), .byteCount(free.bytes)]))
        }
        if let held = report.heldByNames, held > 0 {
            findings.append(factory.finding("heldByNames", .info, arguments: [.integer(Int64(held))]))
        }
        if report.isRefused { findings.append(factory.finding("linkNumberInUnknownPlace", .warning)) }
        return findings
    }
}

extension BookState {
    fileprivate init(_ use: BookUse, policy: FormatPolicy) {
        self.init(
            obstacles: use.obstacles.map(Self.obstacle), unreadable: use.unreadable,
            warnings: use.warnings.map(Self.warning),
            isCopyAllowed: policy.writeBlockers.isEmpty && policy.writeScope == .full)
    }

    private static func obstacle(_ obstacle: BookUse.Obstacle) -> BookObstacle {
        switch obstacle {
        case .sharedWorkbookHistory: .sharedWorkbookHistory
        case .unreadablePart: .unreadablePart
        case .linkListBroken: .linkListBroken
        case .tooManyNames: .tooManyNames
        case .tooManyLinks: .tooManyLinks
        case .tooManyMentions: .tooManyMentions
        }
    }

    private static func warning(_ warning: BookUse.Warning) -> BookWarning {
        switch warning {
        case .indirect: .indirect
        case .vba: .vba
        case .vbaUnreadable: .vbaUnreadable
        case .powerQuery: .powerQuery
        case .activeXBinary: .activeXBinary
        }
    }
}
