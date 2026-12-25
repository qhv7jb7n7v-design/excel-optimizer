import XLCore
import XLModules

/// The Markdown section of A-09. The causes themselves are told in "Problems", where they come first.
public struct OpeningSection: ModuleSection {
    public let module = OpeningAnalyzer().id

    public init() {}

    public func lines(for report: any AnalyzerReport, localizer: Localizer, redaction: Redaction) -> [String] {
        guard let opening = report as? OpeningReport else { return [] }
        var writer = SectionWriter(localizer: localizer, redaction: redaction)
        if !opening.entries.isEmpty {
            writer.paragraph(writer.string("md.a09.found"))
        } else if !opening.isPartial {
            writer.paragraph(writer.string("md.a09.none"))
        }
        if opening.isPartial { writer.paragraph(writer.string("md.a09.partial")) }
        return writer.result
    }
}
