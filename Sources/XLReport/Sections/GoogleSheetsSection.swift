import XLCore
import XLModules

/// The Markdown section of GSHEET-001. Empty for a workbook with nothing of Google Sheets in it.
public struct GoogleSheetsSection: ModuleSection {
    public let module = GoogleSheetsAnalyzer().id

    public init() {}

    public func lines(for report: any AnalyzerReport, localizer: Localizer, redaction: Redaction) -> [String] {
        guard let google = report as? GoogleSheetsReport else { return [] }
        var writer = SectionWriter(localizer: localizer, redaction: redaction)
        func number(_ value: Int) -> String { localizer.integer(Int64(value)) }

        var rows = GoogleKind.allCases.compactMap { kind -> [String]? in
            let (cells, sheets) = google.total(kind)
            return cells > 0 ? [writer.string("md.gsheet.kind.\(kind.rawValue)"), number(cells), number(sheets)] : nil
        }
        if google.frozenErrors > 0 {
            let sheets = google.sheets.count { $0.frozenErrors > 0 }
            rows.append([writer.string("md.gsheet.frozenErrors"), number(google.frozenErrors), number(sheets)])
        }
        if !rows.isEmpty {
            writer.heading("md.gsheet.forms")
            writer.table(["item", "cells", "sheets"], textColumns: 1, rows: rows)
        }

        for (title, functions) in [
            ("md.gsheet.functions", google.frozenFunctions), ("md.gsheet.unknown", google.unknownFunctions),
        ] where !functions.isEmpty {
            writer.heading(title)
            writer.table(
                ["function", "cells"], textColumns: 1,
                rows: functions.map { function in
                    [
                        function.name == "other" ? writer.string("md.gsheet.function.other") : function.name,
                        number(function.cells),
                    ]
                })
        }

        let places = FormulaPlace.allCases.flatMap { place in
            GoogleKind.allCases.compactMap { kind -> [String]? in
                let count = google.places.reduce(0) { $0 + ($1.place == place && $1.kind == kind ? $1.count : 0) }
                guard count > 0 else { return nil }
                return [
                    writer.string("md.a08.place.\(place.rawValue)"), writer.string("md.gsheet.kind.\(kind.rawValue)"),
                    number(count),
                ]
            }
        }
        if !places.isEmpty {
            writer.heading("md.gsheet.places")
            writer.table(["place", "item", "count"], textColumns: 2, rows: places)
        }
        return writer.result
    }
}
