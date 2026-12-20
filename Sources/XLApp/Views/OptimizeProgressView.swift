import SwiftUI
import XLCore
import XLReport

/// What the write shows (design 2.7 §3.5): the step in words, a bar by bytes where there are bytes, the button.
struct WriteProgressScreen: Equatable {
    let title: String
    let step: String
    /// nil: no percent (the first moment, and "Saving": a rename).
    let fraction: Double?
    /// After the commit began the write cannot be stopped; the button does not promise it.
    let canCancel: Bool
    let cancelLabel: String
    /// For VoiceOver: the step and, when there is one, the percent.
    let spoken: String

    init(_ progress: WriteProgress, language: ReportLanguage) {
        let localizer = Localizer(language: language)
        title = localizer.string(UIKey.optimizeProgressTitle.rawValue)
        let key: UIKey =
            switch progress.phase {
            case .verifyingSource: .optimizeProgressVerifyingSource
            case .writing: .optimizeProgressWriting
            case .validating: .optimizeProgressValidating
            case .committing: .optimizeProgressCommitting
            }
        let words = localizer.string(key.rawValue)
        step = words
        let share: Double? =
            progress.phase != .committing && progress.total > 0
            ? min(1, max(0, Double(progress.done) / Double(progress.total))) : nil
        fraction = share
        canCancel = progress.phase != .committing
        cancelLabel = localizer.string(UIKey.optimizeProgressCancel.rawValue)
        spoken = share.map { words + ", " + $0.formatted(.percent.precision(.fractionLength(0))) } ?? words
    }
}

struct OptimizeProgressView: View {
    let screen: WriteProgressScreen
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(screen.title).font(.headline).accessibilityAddTraits(.isHeader)
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(screen.step)
                    if let fraction = screen.fraction {
                        ProgressView(value: fraction)
                    } else {
                        ProgressView().progressViewStyle(.linear)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(screen.spoken)
                Button(screen.cancelLabel, action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .disabled(!screen.canCancel)
            }
        }
        .padding(16)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
        // the steps are said once by `OptimizeAnnouncement`; the percent changes too often to be read out
        .accessibilityAddTraits(.updatesFrequently)
    }
}
