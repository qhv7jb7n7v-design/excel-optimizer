import XLCore
import XLModules

/// The Markdown section of A-03 (design 1.7 §5).
public struct ImagesSection: ModuleSection {
    public let module = ImagesAnalyzer().id

    public init() {}

    public func lines(for report: any AnalyzerReport, localizer: Localizer, redaction: Redaction) -> [String] {
        guard let images = report as? ImagesReport else { return [] }
        let digest = ImagesDigest(images)
        var writer = SectionWriter(localizer: localizer, redaction: redaction)
        if digest.imageCount == 0 {
            writer.paragraph(writer.string("md.a03.none"))
        } else {
            writer.paragraph(
                writer.string(
                    "md.a03.total", [.integer(Int64(digest.imageCount)), .byteCount(digest.footprint)]))
            top(digest, &writer)
            duplicates(digest, &writer)
        }
        external(digest, &writer)
        return writer.result
    }

    private func top(_ digest: ImagesDigest, _ writer: inout SectionWriter) {
        writer.heading("md.a03.top")
        let wording = writer.wording
        let localizer = writer.localizer
        let rows = digest.topImages.map { image in
            [
                image.part.rawValue, wording.imageFormat(image.formatBySignature),
                localizer.byteCount(image.footprint),
                wording.observed(image.pixelSize) {
                    "\(localizer.integer(Int64($0.width))) × \(localizer.integer(Int64($0.height)))"
                },
                wording.observed(image.effectivePPI, wording.decimal),
            ]
        }
        writer.table(["part", "format", "weight", "pixels", "ppi"], textColumns: 2, rows: rows)
    }

    private func duplicates(_ digest: ImagesDigest, _ writer: inout SectionWriter) {
        writer.heading("md.a03.duplicates")
        guard !digest.duplicateGroups.isEmpty else {
            return writer.paragraph(writer.string("md.a03.noDuplicates"))
        }
        writer.paragraph(writer.string("md.a03.redundant", [.byteCount(digest.redundantFootprint)]))
        let items = digest.duplicateGroups.map { group in
            let parts = group.parts.map(\.rawValue).joined(separator: "; ")
            return writer.string("md.a03.group", [.byteCount(group.redundantFootprint), .literal(parts)])
        }
        writer.list(items)
    }

    private func external(_ digest: ImagesDigest, _ writer: inout SectionWriter) {
        guard !digest.externalImages.isEmpty else { return }
        writer.heading("md.a03.external")
        let rows = digest.externalImages.map { image in
            [image.sourcePart.rawValue, image.relationshipId, writer.exported(image.target)]
        }
        writer.table(["part", "relationship", "address"], textColumns: 3, rows: rows)
        writer.paragraph(writer.string("md.a02.hashed"))
    }
}
