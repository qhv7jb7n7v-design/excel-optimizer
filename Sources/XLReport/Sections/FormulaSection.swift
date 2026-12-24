import XLCore
import XLModules

/// The Markdown section of A-08: totals of the workbook. Where the cells are is told by the findings below it, the full
/// list by sheets is in JSON.
public struct FormulaSection: ModuleSection {
    public let module = FormulaAnalyzer().id

    public init() {}

    public func lines(for report: any AnalyzerReport, localizer: Localizer, redaction: Redaction) -> [String] {
        guard let formulas = report as? FormulaReport else { return [] }
        var writer = SectionWriter(localizer: localizer, redaction: redaction)
        cells(formulas, &writer)
        saved(formulas, &writer)
        places(formulas, &writer)
        return writer.result
    }

    private func cells(_ report: FormulaReport, _ writer: inout SectionWriter) {
        let localizer = writer.localizer
        func row(_ key: String, _ cells: Int, _ sheets: String) -> [String] {
            [writer.string("md.a08.\(key)"), localizer.integer(Int64(cells)), sheets]
        }
        var rows = [row("formulas", report.formulas, "")]
        if report.withoutValue > 0 {
            let sheets = report.sheets.count { $0.withoutValue > 0 }
            rows.append(row("withoutValue", report.withoutValue, localizer.integer(Int64(sheets))))
        }
        for kind in FormulaKind.allCases {
            let (cells, sheets) = report.total(kind)
            if cells > 0 { rows.append(row("kind.\(kind.rawValue)", cells, localizer.integer(Int64(sheets)))) }
        }
        guard report.formulas > 0 || rows.count > 1 else { return }
        writer.heading("md.a08.cells")
        writer.table(["item", "cells", "sheets"], textColumns: 1, rows: rows)
    }

    private func saved(_ report: FormulaReport, _ writer: inout SectionWriter) {
        let localizer = writer.localizer
        let all = report.sheets.flatMap(\.saved)
        let rows = CellError.allCases.compactMap { error -> [String]? in
            let found = all.filter { $0.error == error }
            guard !found.isEmpty else { return nil }
            return [
                ReportWording(localizer).cellError(error),
                localizer.integer(Int64(found.reduce(0) { $0 + $1.own })),
                localizer.integer(Int64(found.reduce(0) { $0 + $1.computed })),
            ]
        }
        guard !rows.isEmpty else { return }
        writer.heading("md.a08.saved")
        writer.table(["error", "ownCause", "computed"], textColumns: 1, rows: rows)
    }

    private func places(_ report: FormulaReport, _ writer: inout SectionWriter) {
        let localizer = writer.localizer
        let rows = FormulaPlace.allCases.flatMap { place in
            FormulaKind.allCases.compactMap { kind -> [String]? in
                let count = report.places.reduce(0) { $0 + ($1.place == place && $1.kind == kind ? $1.count : 0) }
                guard count > 0 else { return nil }
                return [
                    writer.string("md.a08.place.\(place.rawValue)"), writer.string("md.a08.kind.\(kind.rawValue)"),
                    localizer.integer(Int64(count)),
                ]
            }
        }
        guard !rows.isEmpty else { return }
        writer.heading("md.a08.places")
        writer.table(["place", "item", "count"], textColumns: 2, rows: rows)
    }
}
