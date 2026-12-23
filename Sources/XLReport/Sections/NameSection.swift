import XLCore
import XLModules

/// The Markdown section of A-06 (design 4.2, 4.3): how many names, which are unused and why the others stay.
public struct NameSection: ModuleSection {
    public let module = NameAnalyzer().id

    public init() {}

    public func lines(for report: any AnalyzerReport, localizer: Localizer, redaction: Redaction) -> [String] {
        guard let names = report as? NameReport else { return [] }
        var writer = SectionWriter(localizer: localizer, redaction: redaction)
        // a workbook without names has no section
        if names.total != 0 {
            counts(names, &writer)
            unused(names, &writer)
            kept(names, &writer)
            list(names, &writer)
            writer.state(names.state)
        }
        return writer.result
    }

    private func counts(_ report: NameReport, _ writer: inout SectionWriter) {
        guard let total = report.total else { return writer.paragraph(writer.string("md.a06.notRead")) }
        writer.heading("md.a06.names")
        let rows = [
            ("total", total), ("broken", report.broken), ("external", report.external), ("hidden", report.hidden),
        ]
        let localizer = writer.localizer
        let cells = rows.map { [writer.string("md.a06.\($0.0)"), localizer.integer(Int64($0.1))] }
        writer.table(["item", "count"], textColumns: 1, rows: cells)
    }

    private func unused(_ report: NameReport, _ writer: inout SectionWriter) {
        guard !report.unused.isEmpty else { return }
        writer.heading("md.a06.unused")
        guard report.unusedCount > 0 else { return writer.paragraph(writer.string("md.a06.noUnused")) }
        let localizer = writer.localizer
        let cells = report.unused.map {
            [writer.string("md.group.\($0.group.rawValue)"), localizer.integer(Int64($0.count))]
        }
        writer.table(["group", "count"], textColumns: 1, rows: cells)
    }

    private func kept(_ report: NameReport, _ writer: inout SectionWriter) {
        guard !report.kept.isEmpty else { return }
        writer.heading("md.a06.kept")
        let localizer = writer.localizer
        let cells = report.kept.map {
            [writer.string("md.keep.\($0.reason.rawValue)"), localizer.integer(Int64($0.count))]
        }
        writer.table(["reason", "count"], textColumns: 1, rows: cells)
    }

    private func list(_ report: NameReport, _ writer: inout SectionWriter) {
        guard !report.listed.isEmpty else { return }
        writer.heading("md.a06.list")
        let cells = report.listed.map { name in
            [
                writer.exported(name.name), name.sheet.map { writer.exported($0) } ?? "—",
                writer.string("md.group.\(name.group.rawValue)"), writer.wording.yesNo(name.isHidden),
            ]
        }
        writer.table(["name", "sheet", "group", "hidden"], textColumns: 4, rows: cells)
        if report.unlisted > 0 {
            writer.paragraph(writer.string("md.a06.more", [.integer(Int64(report.unlisted))]))
        }
    }
}

/// The Markdown section of A-07: the links, their size and what of them can go. An address is always hashed here,
/// a Markdown report being an export.
public struct LinkSection: ModuleSection {
    public let module = LinkAnalyzer().id

    public init() {}

    public func lines(for report: any AnalyzerReport, localizer: Localizer, redaction: Redaction) -> [String] {
        guard let links = report as? LinkReport else { return [] }
        var writer = SectionWriter(localizer: localizer, redaction: redaction)
        if links.total > 0 {
            table(links, &writer)
            amounts(links, &writer)
            // with names, A-06 has said it
            if !links.hasNames { writer.state(links.state) }
        }
        return writer.result
    }

    private func table(_ report: LinkReport, _ writer: inout SectionWriter) {
        guard !report.links.isEmpty else { return }
        writer.heading("md.a07.links")
        let localizer = writer.localizer
        let wording = writer.wording
        let cells = report.links.map { link in
            [
                link.number.map { localizer.integer(Int64($0)) } ?? "—", link.part.rawValue,
                wording.observed(link.address) { writer.exported($0) },
                link.status.map { writer.string("md.linkStatus.\($0.rawValue)") } ?? "—",
                localizer.byteCount(link.bytes),
            ]
        }
        writer.table(["number", "part", "address", "status", "compressed"], textColumns: 4, rows: cells)
        if report.unlisted > 0 {
            writer.paragraph(writer.string("md.a07.more", [.integer(Int64(report.unlisted))]))
        }
    }

    private func amounts(_ report: LinkReport, _ writer: inout SectionWriter) {
        if let now = report.freeNow, let after = report.freeAfterNames {
            writer.paragraph(
                writer.string("md.a07.freeNow", [.integer(Int64(now.count)), .byteCount(now.bytes)]))
            if after.count > now.count {
                writer.paragraph(
                    writer.string("md.a07.freeAfterNames", [.integer(Int64(after.count)), .byteCount(after.bytes)]))
            }
            if let held = report.heldByNames, held > 0 {
                writer.paragraph(writer.string("md.a07.heldByNames", [.integer(Int64(held))]))
            }
        }
        if report.isRefused { writer.paragraph(writer.string("md.a07.refused")) }
    }
}

extension SectionWriter {
    /// Why nothing is offered, and what the search cannot see.
    fileprivate mutating func state(_ state: BookState) {
        if !state.obstacles.isEmpty {
            paragraph(string("md.book.notRemovable"))
            list(state.obstacles.map { string("md.obstacle.\($0.rawValue)") })
        }
        if !state.warnings.isEmpty {
            paragraph(string("md.book.warnings"))
            list(state.warnings.map { string("md.warning.\($0.rawValue)") })
        }
        if !state.isCopyAllowed { paragraph(string("md.book.noCopy")) }
    }
}
