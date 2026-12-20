import AppKit
import SwiftUI
import XLReport

/// The model of the file and what the plan needs to name it.
struct OptimizeContext {
    let model: OptimizationModel
    let source: PlanSource
    /// Analyzes the opened file again (the action of an error that the file itself caused).
    var reopen: @MainActor () -> Void = {}
    /// Shows the copy in Finder. The file was chosen by the user in the save panel, so the sandbox allows it.
    var showInFinder: @MainActor (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
}

/// The last plan the user saw: the result keeps "what was not done and why" from it, and the model may have
/// dropped its estimate by then. A reference, not state: writing it must not redraw the view.
@MainActor
final class LastPlan {
    var screen: PlanScreen?
}

/// The section "Optimization": the plan, the write, the result or the error of the model (design 2.7 §3).
/// The sheet of confirmations and the save panel belong to the window (`OptimizeFlow`).
struct OptimizeSection: View {
    let context: OptimizeContext
    let text: ReportText
    @State private var lastPlan = LastPlan()

    private var language: ReportLanguage { text.localizer.language }

    var body: some View {
        let model = context.model
        VStack(alignment: .leading, spacing: 16) {
            if model.notice == .writeCancelled {
                OptimizeNoticeBanner(
                    text: text(.optimizeNoticeWriteCancelled), dismissLabel: text(.optimizeNoticeDismiss),
                    dismiss: { model.dismissNotice() })
            }
            switch model.phase {
            case .result(let report):
                OptimizeResultView(
                    screen: ResultPresenter(language: language).screen(
                        report, outcome: .saved, plan: lastPlan.screen),
                    showInFinder: { context.showInFinder(report.target) },
                    toPlan: { model.backToPlan() }, toPlanLabel: text(.optimizeResultToPlan),
                    finderLabel: text(.optimizeResultFinder))
            case .nothingToOptimize(let report):
                OptimizeResultView(
                    screen: ResultPresenter(language: language).screen(
                        report, outcome: .nothingToOptimize, plan: lastPlan.screen),
                    showInFinder: nil, toPlan: { model.backToPlan() }, toPlanLabel: text(.optimizeResultToPlan),
                    finderLabel: text(.optimizeResultFinder))
            case .failed(let failure):
                OptimizeFailureView(
                    presentation: ExecutionFailurePresenter(language: language).presentation(failure),
                    perform: { perform($0) })
            case .writing(let progress):
                OptimizeProgressView(
                    screen: WriteProgressScreen(progress, language: language), cancel: { model.cancelWrite() }
                )
                .padding(.horizontal, 20)
                plan.opacity(0.5)
            case .loading, .unavailable, .plan, .confirming, .choosingTarget:
                plan
            }
        }
    }

    @ViewBuilder private var plan: some View {
        let model = context.model
        if let screen = model.planScreen(source: context.source, language: language) {
            let _ = remember(screen)
            OptimizePlanView(
                screen: screen, text: text, isActive: model.isPlanActive,
                toggle: { model.toggle($0) }, save: { model.requestSave() })
        } else {
            VStack(alignment: .leading, spacing: 16) {
                ReportHeading(text(.optimizeSection))
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(text(.optimizeLoading)).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func remember(_ screen: PlanScreen) {
        lastPlan.screen = screen
    }

    /// The button of an error: a way back that the text of the error names.
    private func perform(_ action: ExecutionFailurePresentation.Action) {
        let model = context.model
        switch action {
        case .backToPlan:
            model.backToPlan()
        case .chooseTargetAgain, .confirmAgain:
            // the plan again, then "Save…": the sheet asks what the copy needs, the panel follows
            model.backToPlan()
            model.requestSave()
        case .reopenSource:
            context.reopen()
        }
    }
}

/// A line over the section: "The write was cancelled" and the like. Spoken when it appears (`OptimizeFlow`).
struct OptimizeNoticeBanner: View {
    let text: String
    let dismissLabel: String
    let dismiss: () -> Void

    var body: some View {
        HStack {
            Label(text, systemImage: "info.circle").fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button(dismissLabel, action: dismiss)
        }
        .padding(12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 20)
        .accessibilityElement(children: .contain)
    }
}
