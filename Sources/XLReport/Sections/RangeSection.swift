import XLCore
import XLModules

/// The Markdown section of A-05 (design 3.2, section 3.5): facts about the sheets, no promise of savings.
public struct RangeSection: ModuleSection {
    public let module = RangeAnalyzer().id

    public init() {}

    public func lines(for report: any AnalyzerReport, localizer: Localizer, redaction: Redaction) -> [String] {
        guard let ranges = report as? RangeReport else { return [] }
        var writer = SectionWriter(localizer: localizer, redaction: redaction)
        tails(ranges, &writer)
        rules(ranges, &writer)
        notChecked(ranges, &writer)
        return writer.result
    }

    private func tails(_ report: RangeReport, _ writer: inout SectionWriter) {
        writer.heading("md.a05.tails")
        let localizer = writer.localizer
        let rows: [[String]] = report.sheets.compactMap { sheet in
            guard let tail = sheet.tail, let lastRow = sheet.lastRow,
                tail.emptyCells > 0 || tail.formattedRows > 0 || tail.formattedColumns > 0
            else { return nil }
            return [
                name(sheet, writer), lastRow == 0 ? writer.string("md.a05.noData") : sheet.dataEnd ?? "—",
                localizer.integer(tail.emptyCells),
                localizer.byteCount(tail.emptyCellBytes), localizer.integer(tail.formattedRows),
                localizer.integer(Int64(tail.formattedColumns)),
            ]
        }
        guard !rows.isEmpty else {
            let checked = report.sheets.contains { $0.cells == .checked }
            return writer.paragraph(
                writer.string(checked ? "md.a05.noTails" : "md.a05.noCheckedSheets")
            )
        }
        writer.table(
            ["sheet", "dataEnd", "emptyCells", "emptyWeight", "formattedRows", "formattedColumns"], textColumns: 2,
            rows: rows)
        writer.paragraph(writer.string("md.a05.note"))
        if let block = report.formatBlock {
            writer.paragraph(writer.string("md.a05.block.\(block.rawValue)"))
        }
    }

    private func rules(_ report: RangeReport, _ writer: inout SectionWriter) {
        writer.heading("md.a05.rules")
        let localizer = writer.localizer
        let rows: [[String]] = report.sheets.compactMap { sheet in
            guard let rules = sheet.rules, rules.total > 0 else { return nil }
            return [
                name(sheet, writer), localizer.integer(Int64(rules.total)),
                rules.repeated.map { localizer.integer(Int64($0)) } ?? "—",
                localizer.integer(Int64(rules.brokenReferences)),
            ]
        }
        guard !rows.isEmpty else {
            let checked = report.sheets.contains { $0.formatting == .checked }
            return writer.paragraph(writer.string(checked ? "md.a05.noRules" : "md.a05.noCheckedSheets"))
        }
        writer.table(["sheet", "rules", "repeatedRules", "brokenRules"], textColumns: 1, rows: rows)
    }

    private func notChecked(_ report: RangeReport, _ writer: inout SectionWriter) {
        let items: [String] = report.sheets.compactMap { sheet in
            var reasons: [String] = []
            if sheet.cells != .checked {
                reasons.append(writer.string("md.a05.cells", [.literal(reason(sheet.cells, writer))]))
            }
            if sheet.formatting != .checked {
                reasons.append(writer.string("md.a05.formatting", [.literal(reason(sheet.formatting, writer))]))
            }
            return reasons.isEmpty ? nil : "\(name(sheet, writer)): \(reasons.joined(separator: "; "))"
        }
        guard !items.isEmpty else { return }
        writer.heading("md.a05.notChecked")
        writer.list(items)
    }

    private func reason(_ check: RangeCheck, _ writer: SectionWriter) -> String {
        writer.string("md.a05.reason.\(check.rawValue)")
    }

    private func name(_ sheet: RangeSheet, _ writer: SectionWriter) -> String {
        if case .value(let name) = sheet.name { writer.exported(name) } else { sheet.part.rawValue }
    }
}
