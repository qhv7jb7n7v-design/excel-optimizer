import XLCore
import XLModules

/// What `xlopt optimize` and the App say about the range operations from the report of A-05, so that both say the
/// same: "was N, will be M" and why something is not offered (design 3.2, section 7). Nothing is read here.
public enum OptimizationCounts {
    /// What one operation takes away, as its plan says.
    public struct Removed: Sendable, Equatable {
        public let what: OptimizationCount.What
        public let number: Int64
        /// The sheets whose rules change; empty for rows and columns.
        public let sheets: Set<PartName>
        /// How many of the kind there are, where the plan itself knows; otherwise the analysis counts them.
        var total: Int64?
    }

    /// The rows, columns and rules RANGE-002 and RANGE-003 take away, and the styles STYLE-003 and STYLE-002 do; empty
    /// for every other operation. `withUnused`: STYLE-003 is selected, so STYLE-002 gets what it leaves.
    public static func removed(by opportunity: OptimizationOpportunity, withUnused: Bool = true) -> [Removed] {
        if let styles = opportunity.changeSet.styles, styles.part == .equalNames {
            let merged = merged(styles.basis, withUnused: withUnused)
            return merged > 0
                ? [Removed(what: .mergedStyles, number: merged, sheets: [], total: Int64(styles.basis.names.count))]
                : []
        }
        if let styles = opportunity.changeSet.styles, styles.part == .unusedNames {
            let names = styles.basis.names
            let unused = Int64(names.count { $0.isUnused })
            return unused > 0
                ? [Removed(what: .styles, number: unused, sheets: [], total: Int64(names.count))] : []
        }
        guard
            opportunity.module == LineStyleOptimizer.moduleID || opportunity.module == RuleMergeOptimizer().id
        else { return [] }
        var rows: Int64 = 0
        var columns: Int64 = 0
        var rules: Int64 = 0
        var ruledSheets: Set<PartName> = []
        for change in opportunity.changeSet.changes {
            guard case .editSheet(let edit) = change.action else { continue }
            rows += edit.lines?.expected.rows ?? 0
            columns += edit.lines?.expected.columns ?? 0
            for block in edit.formats {
                rules += Int64(block.rules - block.groups.reduce(0) { $0 + $1.rules.count })
                ruledSheets.insert(change.part)
            }
        }
        return [
            Removed(what: .rows, number: rows, sheets: []),
            Removed(what: .columns, number: columns, sheets: []),
            Removed(what: .rules, number: rules, sheets: ruledSheets),
        ].filter { $0.number > 0 }
    }

    /// The names that have a twin to go into: of each look all but the one of the lowest rank, as far as they may go.
    private static func merged(_ basis: StyleBasis, withUnused: Bool) -> Int64 {
        let names = basis.names.filter { !(withUnused && $0.isUnused) }
        var best: [UInt32: UInt32] = [:]
        for name in names {
            guard let twin = name.twin else { continue }
            best[twin.look] = min(best[twin.look] ?? twin.rank, twin.rank)
        }
        return Int64(names.count { name in name.twin.map { $0.canGo && $0.rank != best[$0.look] } ?? false })
    }

    /// The counts of one opportunity for a selection: only those of STYLE-002 depend on it.
    public static func adjusted(
        _ counts: [OptimizationCount], of opportunity: OptimizationOpportunity,
        among offered: [OptimizationOpportunity], _ selected: Set<OpportunityID>
    ) -> [OptimizationCount] {
        guard opportunity.changeSet.styles?.part == .equalNames else { return counts }
        let found = removed(by: opportunity, withUnused: unusedIsSelected(offered, selected))
        return found.map {
            let total = $0.total ?? 0
            return OptimizationCount(what: $0.what, before: total, after: total - $0.number)
        }
    }

    public static func unusedIsSelected(
        _ offered: [OptimizationOpportunity], _ selected: Set<OpportunityID>
    ) -> Bool {
        offered.contains { $0.changeSet.styles?.part == .unusedNames && selected.contains($0.id) }
    }

    /// How many there are now, from the report of A-05, against what the plan takes. An analysis that counts fewer
    /// than the plan removes is wrong: no "was N" is made of it.
    public static func counts(
        of offered: [OptimizationOpportunity], sheets: [RangeSheet], selected: Set<OpportunityID>? = nil
    ) -> [OpportunityID: [OptimizationCount]] {
        let withUnused = selected.map { unusedIsSelected(offered, $0) } ?? true
        var found: [OpportunityID: [OptimizationCount]] = [:]
        for opportunity in offered {
            let counts = removed(by: opportunity, withUnused: withUnused).compactMap { removed -> OptimizationCount? in
                let total = removed.total ?? total(removed, sheets)
                guard total >= removed.number else { return nil }
                return OptimizationCount(what: removed.what, before: total, after: total - removed.number)
            }
            if !counts.isEmpty { found[opportunity.id] = counts }
        }
        return found
    }

    /// How many of the kind the analysis counts where `removed` takes from.
    static func total(_ removed: Removed, _ sheets: [RangeSheet]) -> Int64 {
        switch removed.what {
        case .rows: sheets.reduce(0) { $0 + ($1.tail?.formattedRows ?? 0) }
        case .columns: sheets.reduce(0) { $0 + Int64($1.tail?.formattedColumns ?? 0) }
        case .rules:
            sheets.filter { removed.sheets.contains($0.part) }.reduce(0) { $0 + Int64($1.rules?.total ?? 0) }
        case .styles, .mergedStyles: removed.total ?? 0
        }
    }

    /// What the texts `md.optimize.count.*` take: "was N, will be M"; of the styles how many go, out of how many.
    public static func arguments(_ count: OptimizationCount, _ localizer: Localizer) -> [TextArgument] {
        let numbers =
            count.what == .styles || count.what == .mergedStyles
            ? [count.before - count.after, count.before] : [count.before, count.after]
        return numbers.map { .literal(localizer.integer($0)) }
    }

    // MARK: what is not offered, and why

    /// The findings that say why an operation does not reach a sheet or the workbook.
    public static let reasonCodes: Set<String> = [
        "RANGE-001.formatDependentFormulas", "RANGE-001.binaryWorkbook", "RANGE-001.unsupportedEncoding",
        "RANGE-001.unreadableSheet", "RANGE-001.limitExceeded", "RANGE-001.tailNoData", "RANGE-002.unreadableSheet",
        "RANGE-003.unreadableSheet", "RANGE-003.unexpectedMarkup", "RANGE-003.limitExceeded", "A-05.partUnreadable",
        "NAME-001.sharedWorkbookHistory", "NAME-001.linkListBroken", "NAME-001.unreadablePart",
        "NAME-001.tooManyNames", "NAME-001.tooManyLinks", "NAME-001.tooManyMentions", "NAME-001.partUnreadable",
        "LINK-001.sharedWorkbookHistory", "LINK-001.linkListBroken", "LINK-001.unreadablePart",
        "LINK-001.tooManyNames", "LINK-001.tooManyLinks", "LINK-001.tooManyMentions", "LINK-001.partUnreadable",
        "LINK-001.linkNumberInUnknownPlace", "LINK-001.notExternalLink", "LINK-001.relationshipUsed",
        "STYLE-003.binaryWorkbook", "STYLE-003.noStyleSheet", "STYLE-003.unexpectedMarkup",
        "STYLE-003.invalidReference", "STYLE-003.limitExceeded", "STYLE-003.unsupportedEncoding",
        "STYLE-003.unreadableTable", "STYLE-002.binaryWorkbook", "STYLE-002.noStyleSheet",
        "STYLE-002.unexpectedMarkup", "STYLE-002.invalidReference", "STYLE-002.limitExceeded",
        "STYLE-002.unsupportedEncoding", "STYLE-002.unreadableTable", "STYLE-002.macroFunction",
    ]

    /// What the findings say once this selection is known. A sheet without data stays as it is until
    /// `RANGE-001.noData` is selected; then the finding says what goes from it instead. For `xlopt` and the App.
    public static func findings(
        _ findings: [Finding], selected: Set<OpportunityID>, of offered: [OptimizationOpportunity]
    ) -> [Finding] {
        guard selected.contains(RangeTrimOptimizer.noDataID),
            let clearing = offered.first(where: { $0.id == RangeTrimOptimizer.noDataID })
        else { return findings }
        var cells: [PartName: Int64] = [:]
        for change in clearing.changeSet.changes {
            if case .editSheet(let edit) = change.action { cells[change.part] = edit.cells?.expected.cells }
        }
        return findings.map { finding in
            guard finding.code.rawValue == "RANGE-001.tailNoData",
                case .sheet(.part(let part)) = finding.subjects.first, let count = cells[part],
                let name = finding.message.arguments.first
            else { return finding }
            return Finding(
                code: FindingCode(module: RangeTrimOptimizer.moduleID, name: "noDataCleared"), severity: .info,
                message: LocalizedText(
                    key: "finding.RANGE-001.noDataCleared", arguments: [name, .integer(count)]),
                subjects: finding.subjects)
        }
    }

    /// The reasons among the findings of A-05, each naming its sheet where it is known.
    public static func reasons(in findings: [Finding], sheets: [RangeSheet]) -> [Finding] {
        findings.filter { reasonCodes.contains($0.code.rawValue) }.map { finding in
            guard finding.code.rawValue == "RANGE-001.formatDependentFormulas",
                case .sheet(.part(let part)) = finding.subjects.first
            else { return finding }
            let sheet = sheets.first { $0.part == part }
            let name: TextArgument =
                if case .value(let value) = sheet?.name { .sensitive(value) } else { .part(part) }
            return Finding(
                code: finding.code, severity: finding.severity,
                message: LocalizedText(key: finding.message.key + ".sheet", arguments: [name]),
                subjects: finding.subjects)
        }
    }
}
