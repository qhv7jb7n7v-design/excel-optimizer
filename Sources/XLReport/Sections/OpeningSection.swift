import XLCore
import XLModules

/// The Markdown section of A-09. The causes themselves are told in "Problems", where they come first.
public struct OpeningSection: ModuleSection {
    public let module = OpeningAnalyzer().id

    public init() {}

    public func lines(for report: any AnalyzerReport, localizer: Localizer, redaction: Redaction) -> [String] {
        lines(for: report, among: [], localizer: localizer, redaction: redaction)
    }

    /// Other modules find such causes too, and "none is known" under a report that begins with them would be wrong.
    public func lines(
        for report: any AnalyzerReport, among findings: [Finding], localizer: Localizer, redaction: Redaction
    ) -> [String] {
        guard let opening = report as? OpeningReport else { return [] }
        var writer = SectionWriter(localizer: localizer, redaction: redaction)
        if !opening.entries.isEmpty {
            writer.paragraph(writer.string("md.a09.found"))
        } else if !opening.isPartial {
            let hasOthers = findings.contains { ProblemCatalog.topic(of: $0) == .opening }
            writer.paragraph(writer.string(hasOthers ? "md.a09.others" : "md.a09.none"))
        }
        if opening.isPartial { writer.paragraph(writer.string("md.a09.partial")) }
        return writer.result
    }
}
