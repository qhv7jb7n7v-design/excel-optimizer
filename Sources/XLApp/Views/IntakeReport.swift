import SwiftUI
import XLCore
import XLReport

/// The report of the session on the screen of `ReportView`. The presenter runs in `body`, and `.equatable()`
/// keeps it from running again while the file is the same: the window redraws on every drag over it.
struct IntakeReport: View, Equatable {
    let result: AnalysisResult
    let language: ReportLanguage
    /// The optimization of this file; nil when it has none (a refusal, an analysis only).
    var optimization: OptimizationModel?
    /// The repair of a file Excel may not open; nil: none.
    var repair: ContentModel?
    /// "Repair the Workbook" of the advanced view (not part of the equality either).
    var openRepair: @MainActor () -> Void = {}
    /// The replacements for a workbook of Google Sheets that opens as it is; nil: none, or chosen already.
    var adaptation: ContentModel?
    /// "Adapt for Excel" of the advanced view (not part of the equality either).
    var openAdaptation: @MainActor () -> Void = {}
    /// From the adapted workbook back to the ordinary copy; nil: the workbook was repaired, or not adapted.
    var returnToBook: (@MainActor () -> Void)?
    /// "Analyze the file again" of an error (not part of the equality: it only reaches the session).
    var reopen: @MainActor () -> Void = {}
    /// The simple view of the same file; nil: the advanced one.
    var simple: SimpleContext?

    /// Without a hash (the file did not open, or the disk failed half way) the name and size do not tell
    /// two files apart, so such reports are never equal: the screen is built again, not kept from another file.
    nonisolated static func == (left: Self, right: Self) -> Bool {
        guard let leftHash = left.result.file.sha256, let rightHash = right.result.file.sha256 else { return false }
        return left.language == right.language && left.optimization === right.optimization
            && left.repair === right.repair && left.adaptation === right.adaptation
            && left.simple?.isOverReport == right.simple?.isOverReport
            && (left.simple == nil) == (right.simple == nil)
            && left.result.file.name.value == right.result.file.name.value
            && left.result.file.size == right.result.file.size && leftHash == rightHash
    }

    var body: some View {
        let screen = ReportPresenter(language: language).screen(result)
        let source = PlanSource(name: result.file.name.value, size: result.file.size)
        if let simple {
            SimpleRootView(
                context: simple, report: screen, policy: result.snapshot.policy, source: source, language: language)
        } else {
            ReportView(
                screen: screen, language: language,
                optimize: optimization.map {
                    OptimizeContext(
                        model: $0, source: source, repair: repair, reopen: reopen, returnToBook: returnToBook)
                },
                repair: repair.map {
                    RepairContext(
                        model: $0, open: openRepair,
                        verdict: result.snapshot.policy.repairable.map {
                            VerdictPresentation(policy: $0, localizer: Localizer(language: language))
                        })
                },
                adaptation: adaptation.map {
                    RepairContext(model: $0, open: openAdaptation, ordinary: optimization)
                })
        }
    }
}
