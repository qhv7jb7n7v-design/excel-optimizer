import XLCore
import XLModules

/// "The workbook may not open in Excel" (cards A-08, A-09 and GSHEET-001): what to show before a copy is saved,
/// so that the fault of the original is not taken for ours. It is a notice, not a question: nothing depends on the answer.
public struct OpeningWarning: Sendable, Equatable {
    public let title: String
    /// One line for each finding; the names of sheets are as the caller lets them out.
    public let reasons: [String]
    /// The cause is in the original, and the copy behaves the same; of names alone: their removal may help.
    public let note: String

    /// nil: nothing in `findings` says so.
    ///
    /// - Parameter findings: all findings of the analysis (`WorkbookSnapshot.modules`, `AnalysisReport.modules`).
    public init?(_ findings: [Finding], localizer: Localizer, redaction: Redaction) {
        let found = findings.filter { ProblemCatalog.topic(of: $0) == .opening }.inReportOrder
        guard !found.isEmpty else { return nil }
        title = localizer.string("problem.opening.title")
        reasons = found.map { localizer.text($0.message, redaction: redaction) }
        note = localizer.string(
            found.allSatisfy(ProblemCatalog.isInNames) ? "problem.opening.noteNames" : "problem.opening.note")
    }

    /// Whether everything that may give such a finding looked at all of the workbook. If not, there may be reasons
    /// nobody has seen, and nobody may promise that they are gone.
    public static func isChecked(_ modules: [ModuleResult]) -> Bool {
        let looked = modules.filter { module in
            ProblemCatalog.kinds.contains {
                $0.topic == .opening && $0.code.rawValue.hasPrefix(module.module.rawValue + ".")
            }
        }
        return looked.contains { $0.report is OpeningReport }
            && looked.allSatisfy { module in
                module.status == .completed && (module.report as? OpeningReport)?.isPartial != true
            }
    }
}
