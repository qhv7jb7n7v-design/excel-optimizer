import XLCore
import XLModules
import XLReport

/// What a written copy no longer has, in things and not in bytes. The numbers are those of the plan the write was made
/// from: Execution stops when it cuts another number of them, and the check before the commit counts again.
struct Cleanup: Sendable, Equatable {
    /// In the order of the screen.
    enum Kind: String, Sendable, CaseIterable {
        case cells, styles, equalStyles, names, links, rules, rows, columns, printer, thumbnail, calcChain
    }

    struct Item: Sendable, Equatable {
        let kind: Kind
        /// Bytes for `.calcChain`: it is one thing, and its size is what it is removed for.
        let number: Int64
    }

    let items: [Item]
    /// What the denser packing saved; 0 or less: nothing to say.
    let packed: Int64

    init(items: [Item], packed: Int64) {
        self.items = items
        self.packed = packed
    }

    init(_ report: ExecutionReport, of offered: [OptimizationOpportunity]) {
        let selected = Set(report.selected)
        let done = offered.filter { selected.contains($0.id) }
        var numbers: [Kind: Int64] = [:]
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
                    case .styles: .styles
                    case .mergedStyles: .equalStyles
                    }
                numbers[kind, default: 0] += removed.number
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
        }
        items = Kind.allCases.compactMap { kind in
            numbers[kind].flatMap { $0 > 0 ? Item(kind: kind, number: $0) : nil }
        }
        packed = saved("PKG-001")
    }

    private static func deleted(_ operation: OptimizationOpportunity) -> Int64 {
        Int64(operation.changeSet.changes.count { $0.action == .delete })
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
