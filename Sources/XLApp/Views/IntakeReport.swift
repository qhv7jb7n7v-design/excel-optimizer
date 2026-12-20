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
    /// "Analyze the file again" of an error (not part of the equality: it only reaches the session).
    var reopen: @MainActor () -> Void = {}

    /// Without a hash (the file did not open, or the disk failed half way) the name and size do not tell
    /// two files apart, so such reports are never equal: the screen is built again, not kept from another file.
    nonisolated static func == (left: Self, right: Self) -> Bool {
        guard let leftHash = left.result.file.sha256, let rightHash = right.result.file.sha256 else { return false }
        return left.language == right.language && left.optimization === right.optimization
            && left.result.file.name.value == right.result.file.name.value
            && left.result.file.size == right.result.file.size && leftHash == rightHash
    }

    var body: some View {
        ReportView(
            screen: ReportPresenter(language: language).screen(result), language: language,
            optimize: optimization.map {
                OptimizeContext(
                    model: $0, source: PlanSource(name: result.file.name.value, size: result.file.size),
                    reopen: reopen)
            })
    }
}
