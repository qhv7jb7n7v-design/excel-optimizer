import XLCore
import XLModules

/// The Markdown section of A-02 (design 1.7 §5).
public struct StructureSection: ModuleSection {
    public let module = StructureAnalyzer().id

    public init() {}

    public func lines(for report: any AnalyzerReport, localizer: Localizer, redaction: Redaction) -> [String] {
        guard let structure = report as? WorkbookStructure else { return [] }
        let digest = StructureDigest(structure)
        var writer = SectionWriter(localizer: localizer, redaction: redaction)
        if digest.isPackageLevelOnly { writer.paragraph(writer.string("md.a02.packageLevel")) }
        sheets(digest, &writer)
        names(digest, &writer)
        macros(digest, &writer)
        links(digest, &writer)
        styles(digest, &writer)
        return writer.result
    }

    private func sheets(_ digest: StructureDigest, _ writer: inout SectionWriter) {
        writer.heading("md.a02.sheets")
        guard !digest.sheets.isEmpty else { return writer.paragraph(writer.string("md.a02.noSheets")) }
        if !digest.sheetOrderKnown { writer.paragraph(writer.string("md.a02.orderUnknown")) }
        let wording = writer.wording
        let count = writer.localizer.integer
        let rows = digest.sheets.map { sheet in
            let name =
                if case .value(let name) = sheet.name { writer.exported(name) } else { sheet.part?.rawValue ?? "—" }
            return [
                name, sheet.kind.map(wording.sheetKind) ?? "—", wording.observed(sheet.state, wording.sheetState),
                wording.observed(sheet.dimension) { $0 }, count(Int64(sheet.tableCount)),
                count(Int64(sheet.pivotTableCount)), count(Int64(sheet.chartCount)),
            ]
        }
        writer.table(
            ["sheet", "kind", "visibility", "range", "tables", "pivots", "charts"], textColumns: 4, rows: rows)
    }

    private func names(_ digest: StructureDigest, _ writer: inout SectionWriter) {
        writer.heading("md.a02.names")
        if case .absent = digest.definedNames { return writer.paragraph(writer.string("md.a02.noNames")) }
        let text = writer.wording.observed(digest.definedNames) { counts in
            writer.string(
                "md.a02.names.counts",
                [.integer(Int64(counts.total)), .integer(Int64(counts.hidden)), .integer(Int64(counts.local))])
        }
        writer.paragraph(text)
    }

    private func macros(_ digest: StructureDigest, _ writer: inout SectionWriter) {
        writer.heading("md.a02.macros")
        let wording = writer.wording
        var items = [writer.string("md.a02.hasMacros", [.literal(wording.yesNo(digest.macros.hasMacros))])]
        if let vba = digest.macros.vba {
            items.append(writer.string("md.a02.vbaSigned", [.literal(wording.yesNo(vba.isSigned))]))
        }
        writer.list(items)
    }

    private func links(_ digest: StructureDigest, _ writer: inout SectionWriter) {
        writer.heading("md.a02.links")
        guard !digest.externalLinks.isEmpty else { return writer.paragraph(writer.string("md.a02.noLinks")) }
        let wording = writer.wording
        let rows = digest.externalLinks.map { link in
            [
                link.part.rawValue, wording.observed(link.kind, wording.linkKind),
                wording.observed(link.target) { writer.exported($0) },
            ]
        }
        writer.table(["part", "kind", "address"], textColumns: 3, rows: rows)
        writer.paragraph(writer.string("md.a02.hashed"))
    }

    private func styles(_ digest: StructureDigest, _ writer: inout SectionWriter) {
        writer.heading("md.a02.styles")
        let styles: StyleCounts
        switch digest.styles {
        case .value(let counts): styles = counts
        case .absent: return writer.paragraph(writer.string("md.a02.noStyles"))
        case .unavailable(let reason): return writer.paragraph(writer.wording.noData(reason))
        }
        let counts: [(String, Int)] = [
            ("numFmts", styles.numFmts), ("fonts", styles.fonts), ("fills", styles.fills),
            ("borders", styles.borders), ("cellStyleXfs", styles.cellStyleXfs), ("cellXfs", styles.cellXfs),
            ("dxfs", styles.dxfs), ("cellStylesBuiltIn", styles.cellStylesBuiltIn),
            ("cellStylesCustom", styles.cellStylesCustom), ("tableStylesCustom", styles.tableStylesCustom),
        ]
        let rows = counts.map { key, value in
            [writer.string("md.a02.style.\(key)"), writer.localizer.integer(Int64(value))]
        }
        writer.table(["item", "count"], textColumns: 1, rows: rows)
        if !styles.declaredCountMismatches.isEmpty {
            let names = writer.wording.styleCollections(styles.declaredCountMismatches)
            writer.paragraph(writer.string("md.a02.styleMismatch", [.literal(names)]))
        }
    }
}
