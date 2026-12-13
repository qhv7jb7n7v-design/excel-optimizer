import SwiftUI
import XLCore
import XLReport

/// The report of the session on the screen of `ReportView`. The presenter runs in `body`, and `.equatable()`
/// keeps it from running again while the file is the same: the window redraws on every drag over it.
struct IntakeReport: View, Equatable {
    let result: AnalysisResult
    let language: ReportLanguage

    nonisolated static func == (left: Self, right: Self) -> Bool {
        left.language == right.language && left.result.file.name.value == right.result.file.name.value
            && left.result.file.size == right.result.file.size && left.result.file.sha256 == right.result.file.sha256
    }

    var body: some View {
        ReportView(screen: ReportPresenter(language: language).screen(result), language: language)
    }
}
