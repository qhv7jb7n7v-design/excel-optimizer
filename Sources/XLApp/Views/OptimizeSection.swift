import SwiftUI
import XLReport

/// The model of the file and what the plan needs to name it.
struct OptimizeContext {
    let model: OptimizationModel
    let source: PlanSource
}

/// The section "Optimization": the plan of the model, or a wait while it is made (design 2.7 §3.2).
struct OptimizeSection: View {
    let context: OptimizeContext
    let text: ReportText

    var body: some View {
        let model = context.model
        if let screen = model.planScreen(source: context.source, language: text.localizer.language) {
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
}
