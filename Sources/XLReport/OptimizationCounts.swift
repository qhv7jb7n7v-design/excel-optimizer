import XLCore
import XLModules

/// "Was N, will be M" of the operations that are counted in things, not only in bytes (design 3.2, section 7):
/// shared by `xlopt optimize` and the App, so that both say the same numbers.
public enum OptimizationCounts {
    /// Reads how many there are now with A-05, which reads nothing the optimizers have not read. Nothing is read when
    /// no offered operation is counted so.
    public static func read(
        of offered: [OptimizationOpportunity], package: any ReadOnlyPackage, context: AnalysisContext
    ) async throws -> [OpportunityID: [OptimizationCount]] {
        guard offered.contains(where: isCounted) else { return [:] }
        let sheets = try await RangeAnalyzer().analyze(package, context: context).report.sheets
        return counts(of: offered, sheets: sheets)
    }

    /// What RANGE-002 and RANGE-003 take away is in their plans, how many there are now is in the report of A-05.
    public static func counts(
        of offered: [OptimizationOpportunity], sheets: [RangeSheet]
    ) -> [OpportunityID: [OptimizationCount]] {
        var found: [OpportunityID: [OptimizationCount]] = [:]
        for opportunity in offered where isCounted(opportunity) {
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
            let totals: [(OptimizationCount.What, Int64, Int64)] = [
                (.rows, sheets.reduce(0) { $0 + ($1.tail?.formattedRows ?? 0) }, rows),
                (.columns, sheets.reduce(0) { $0 + Int64($1.tail?.formattedColumns ?? 0) }, columns),
                (
                    .rules,
                    sheets.filter { ruledSheets.contains($0.part) }.reduce(0) { $0 + Int64($1.rules?.total ?? 0) },
                    rules
                ),
            ]
            found[opportunity.id] = totals.compactMap { what, total, taken in
                guard taken > 0 else { return nil }
                let before = max(total, taken)
                return OptimizationCount(what: what, before: before, after: before - taken)
            }
        }
        return found
    }

    private static func isCounted(_ opportunity: OptimizationOpportunity) -> Bool {
        opportunity.module == LineStyleOptimizer.moduleID || opportunity.module == RuleMergeOptimizer().id
    }
}
