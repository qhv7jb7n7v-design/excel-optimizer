import XLCore
import XLModules

/// The Markdown section of A-01 (design 1.7 §5).
public struct WeightMapSection: ModuleSection {
    public let module = WeightMapAnalyzer().id

    public init() {}

    public func lines(for report: any AnalyzerReport, localizer: Localizer, redaction: Redaction) -> [String] {
        guard let map = report as? WeightMap else { return [] }
        let digest = WeightMapDigest(map)
        var writer = SectionWriter(localizer: localizer, redaction: redaction)
        let size = localizer.byteCount
        let wording = writer.wording

        writer.heading("md.a01.categories")
        writer.table(
            ["category", "weight", "share", "compressed", "uncompressed", "parts"], textColumns: 1,
            rows: digest.categories.map { row in
                [
                    wording.category(row.category), size(row.footprint), wording.percent(row.share),
                    size(row.compressedSize), size(row.uncompressedSize), localizer.integer(Int64(row.partCount)),
                ]
            })

        if !digest.topParts.isEmpty {
            writer.heading("md.a01.topParts")
            writer.table(
                ["part", "category", "weight", "uncompressed"], textColumns: 2,
                rows: digest.topParts.map { part in
                    [
                        part.name.rawValue, wording.category(part.category), size(part.footprint),
                        size(part.uncompressedSize),
                    ]
                })
        }

        if !digest.sheets.isEmpty {
            writer.heading("md.a01.sheets")
            let rows = digest.sheets.map { sheet in
                let name =
                    if case .value(let name) = sheet.name { writer.exported(name) } else { sheet.part.rawValue }
                return [name, size(sheet.footprint), size(sheet.uncompressedSize)]
            }
            writer.table(["sheet", "weight", "uncompressed"], textColumns: 1, rows: rows)
        }

        writer.paragraph(writer.string("md.a01.unaccounted", [.byteCount(digest.unaccountedBytes)]))
        return writer.result
    }
}
