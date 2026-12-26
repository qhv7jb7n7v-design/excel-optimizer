import AppKit
import SwiftUI
import XLCore
import XLReport

/// The model of the file and what the plan needs to name it.
struct OptimizeContext {
    let model: OptimizationModel
    let source: PlanSource
    /// Of a repaired workbook: what its result lists.
    var repair: ContentModel?
    /// Analyzes the opened file again (the action of an error that the file itself caused).
    var reopen: @MainActor () -> Void = {}
    /// Of a workbook adapted for Excel: back to the ordinary copy; nil when there is no such way.
    var returnToBook: (@MainActor () -> Void)?
    /// Shows the copy in Finder. The file was chosen by the user in the save panel, so the sandbox allows it.
    var showInFinder: @MainActor (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
    var excel = ExcelOpener.system
}

/// The section "Optimization": the plan, the write, the result or the error of the model (design 2.7 §3).
/// The sheet of confirmations and the save panel belong to the window (`OptimizeFlow`).
struct OptimizeSection: View {
    let context: OptimizeContext
    let text: ReportText
    @State private var throttle = ThrottleBox()
    /// Set by the buttons that lead back to the plan: VoiceOver continues from the plan, not from nowhere.
    @State private var focusPlan = false
    @Environment(\.saveRepairList) private var saveList

    private var language: ReportLanguage { text.localizer.language }

    var body: some View {
        let model = context.model
        VStack(alignment: .leading, spacing: 16) {
            if model.notice == .writeCancelled {
                OptimizeNoticeBanner(
                    text: text(.optimizeNoticeWriteCancelled), dismissLabel: text(.optimizeNoticeDismiss),
                    dismiss: { model.dismissNotice() })
            }
            if model.repaired != nil, case .plan = model.phase {
                Label(words.said(.notSaved), systemImage: "info.circle")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.repaired != nil, let leave = context.returnToBook, Self.mayLeave(model.phase) {
                Button(text(.googleAdvReturn), action: leave)
            }
            switch model.phase {
            case .result(let report):
                OptimizeResultView(
                    screen: Self.resultScreen(report, outcome: .saved, context: context, language: language),
                    showInFinder: { context.showInFinder(report.target) },
                    openInExcel: Self.openInExcel(report.target, excel: context.excel, text: text),
                    toPlan: { backToPlan() }, toPlanLabel: text(.optimizeResultToPlan),
                    finderLabel: text(.optimizeResultFinder),
                    checkWords: (text(.optimizeA11yCheckPassed), text(.optimizeA11yCheckFailed)),
                    repair: repairInput.map { words.savedPart($0) },
                    saveList: {
                        guard let input = repairInput else { return }
                        saveList(input)
                    })
            case .nothingToOptimize(let report):
                OptimizeResultView(
                    screen: Self.resultScreen(
                        report, outcome: .nothingToOptimize, context: context, language: language),
                    showInFinder: nil, toPlan: { backToPlan() }, toPlanLabel: text(.optimizeResultToPlan),
                    finderLabel: text(.optimizeResultFinder),
                    checkWords: (text(.optimizeA11yCheckPassed), text(.optimizeA11yCheckFailed)))
            case .failed(let failure):
                OptimizeFailureView(
                    presentation: ExecutionFailurePresenter(
                        language: language, mode: context.repair?.mode ?? .repair
                    ).presentation(failure),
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
        // the figure turns exact after a click or at the start: said, but not more often than every 2 s
        .onChange(of: model.estimateStatus) { _, status in
            guard status == .exact, case .plan = model.phase,
                let words = OptimizeAnnouncement.exactTotal(
                    of: model.planScreen(source: context.source, language: language)),
                throttle.throttle.allows()
            else { return }
            Announcement.post(words)
        }
        .onChange(of: model.phase.stage) { _, stage in
            if stage != .plan { focusPlan = false }
        }
    }

    /// Not under a write, a sheet or a panel.
    private static func mayLeave(_ phase: OptimizationModel.Phase) -> Bool {
        switch phase {
        case .plan, .unavailable, .failed, .nothingToOptimize, .result: true
        case .loading, .confirming, .choosingTarget, .writing: false
        }
    }

    /// Of the repair, or of the replacements for Google Sheets.
    private var words: ContentPresenter { ContentPresenter(language: language, mode: context.repair?.mode ?? .repair) }

    private var repairInput: RepairInput? {
        guard context.model.repaired != nil else { return nil }
        // the causes are for the screen of the choice
        return context.repair?.input(fileName: context.source.name, causes: [])
    }

    static func openInExcel(_ copy: URL, excel: ExcelOpener, text: ReportText) -> OpenInExcel? {
        guard excel.isAvailable else { return nil }
        let localizer = text.localizer
        return OpenInExcel(
            label: text(.optimizeResultExcel),
            hint: ExcelOpener.isTemplate(copy) ? text(.optimizeResultExcelTemplate) : nil,
            open: { await excel.open(copy).map { ExcelOpener.message($0, localizer: localizer) } })
    }

    private func backToPlan() {
        focusPlan = true
        context.model.backToPlan()
    }

    @ViewBuilder private var plan: some View {
        let model = context.model
        if let screen = model.planScreen(source: context.source, language: language) {
            OptimizePlanView(
                screen: screen, text: text, isActive: model.isPlanActive, takesFocus: focusPlan,
                toggle: { model.toggle($0) }, save: { model.requestSave() },
                namesList: { await model.namesList() }, isSource: { model.isSource($0) })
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

    /// Everything from the report and the model: a section made again shows the same.
    static func resultScreen(
        _ report: ExecutionReport, outcome: ResultScreen.Outcome, context: OptimizeContext, language: ReportLanguage
    ) -> ResultScreen {
        var screen = ResultPresenter(language: language).screen(
            report, outcome: outcome,
            plan: context.model.savedPlanScreen(source: context.source, language: language),
            repairSaved: context.model.repaired.map { $0.source - $0.corrected } ?? 0)
        if context.model.repaired != nil, screen.semanticsPassed != false {
            // the copy was compared with the corrected workbook, and that one with the original
            screen.semantics = ContentPresenter(language: language, mode: context.repair?.mode ?? .repair)
                .said(.same)
            screen.semanticsPassed = true
        }
        return screen
    }

    /// The button of an error: a way back that the text of the error names.
    private func perform(_ action: ExecutionFailurePresentation.Action) {
        let model = context.model
        switch action {
        case .backToPlan, .repairAgain:
            backToPlan()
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
