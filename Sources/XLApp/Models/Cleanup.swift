import XLCore
import XLModules
import XLReport

/// What a written copy no longer has, in things and not in bytes. The numbers are those of the plan the write was made
/// from: Execution stops when it cuts another number of them, and the check before the commit counts again.
struct Cleanup: Sendable, Equatable {
    /// In the order of the screen.
    enum Kind: String, Sendable, CaseIterable {
        case cells, styles, names, links, rules, rows, columns, printer, thumbnail, calcChain
    }

    struct Item: Sendable, Equatable {
        let kind: Kind
        /// What went. Bytes for `.calcChain`: it is one thing, and its size is what it is removed for.
        let removed: Int64
        /// How many there were in the workbook; nil when nobody counted them.
        let before: Int64?
    }

    let items: [Item]
    /// What the denser packing saved; 0 or less: nothing to say.
    let packed: Int64

    init(items: [Item], packed: Int64) {
        self.items = items
        self.packed = packed
    }

    /// `sheets`: what the analysis counted. `findings`: those of the plan, which name what had to stay.
    init(
        _ report: ExecutionReport, of offered: [OptimizationOpportunity], sheets: [RangeSheet], findings: [Finding]
    ) {
        let selected = Set(report.selected)
        let done = offered.filter { selected.contains($0.id) }
        var numbers: [Kind: Int64] = [:]
        var totals: [Kind: Int64] = [
            .cells: sheets.reduce(0) { $0 + ($1.tail?.emptyCells ?? 0) },
            .rows: sheets.reduce(0) { $0 + ($1.tail?.formattedRows ?? 0) },
            .columns: sheets.reduce(0) { $0 + Int64($1.tail?.formattedColumns ?? 0) },
            .rules: sheets.reduce(0) { $0 + Int64($1.rules?.total ?? 0) },
        ]
        func saved(_ id: String) -> Int64 { report.savings.first { $0.id.rawValue == id }?.bytes ?? 0 }

        let withUnused = OptimizationCounts.unusedIsSelected(offered, selected)
        for operation in done {
            for change in operation.changeSet.changes {
                if case .editSheet(let edit) = change.action, let cells = edit.cells {
                    numbers[.cells, default: 0] += cells.expected.cells
                }
            }
            for removed in OptimizationCounts.removed(by: operation, withUnused: withUnused) {
                let kind: Kind =
                    switch removed.what {
                    case .rows: .rows
                    case .columns: .columns
                    case .rules: .rules
                    // the unused and the repeated ones are parts of one list
                    case .styles, .mergedStyles: .styles
                    }
                numbers[kind, default: 0] += removed.number
                if let total = removed.total { totals[kind] = total }
            }
            switch operation.id.rawValue {
            case "META-001.printerSettings": numbers[.printer] = Self.deleted(operation)
            case "META-001.thumbnail": numbers[.thumbnail] = 1
            case "PKG-003": numbers[.calcChain] = saved("PKG-003")
            default: break
            }
        }
        if let book = Self.book(done) {
            numbers[.names] = Int64(book.removedNames.count)
            numbers[.links] = Int64(book.removedLinks.count)
            let basis = done.lazy.compactMap(\.changeSet.book?.basis).first
            totals[.names] = basis.map { Int64($0.names) }
            totals[.links] = basis.map { Int64($0.links.count) }
        }
        // these two go as a whole or not at all
        for kind in [Kind.thumbnail, .calcChain] { totals[kind] = numbers[kind] }
        let kept = Int64(findings.count { $0.code.rawValue == "META-001.printerSettingsPresent" })
        totals[.printer] = numbers[.printer].map { $0 + kept }
        items = Kind.allCases.compactMap { kind in
            guard let removed = numbers[kind], removed > 0 else { return nil }
            // a count smaller than what went is wrong: no "was N" is made of it
            return Item(kind: kind, removed: removed, before: totals[kind].flatMap { $0 >= removed ? $0 : nil })
        }
        packed = saved("PKG-001")
    }

    private static func deleted(_ operation: OptimizationOpportunity) -> Int64 {
        Int64(operation.changeSet.changes.count { $0.action == .delete && !$0.part.rawValue.hasSuffix(".rels") })
    }

    /// Which names and links go depends on what is selected together: a name that another one needs stays.
    private static func book(_ done: [OptimizationOpportunity]) -> BookOutcome? {
        let asked = done.filter { $0.changeSet.book != nil }
        guard !asked.isEmpty else { return nil }
        // the copy is written, so the real policy let the workbook be edited
        let policy = FormatPolicy(verdict: .spreadsheet, canAnalyze: true, writeScope: .full)
        let planner = try? Planner(policy: policy, opportunities: asked)
        return (try? planner?.plan(selection: Set(asked.map(\.id))))?.book
    }
}
