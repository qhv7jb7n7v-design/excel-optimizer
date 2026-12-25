import XLCore
import XLReport

// The one place where the raw state of `OptimizationModel` becomes what `PlanPresenter` takes (design 2.7 §3.2):
// the phase and the unavailable reasons turn into `PlanScreen.availability` and the banners there, because the
// presenter reads them from the same proposal. No SwiftUI here.

extension PlanInput {
    func with(source: PlanSource) -> PlanInput {
        PlanInput(
            proposal: proposal, source: source, selection: selection, status: status, chosen: chosen,
            separate: separate, selected: selected, gross: gross, heuristic: heuristic, integrity: integrity,
            counts: counts, reasons: reasons, sheetNames: sheetNames, nameTicks: nameTicks,
            repaired: repaired)
    }
}

extension OptimizationModel {
    /// nil while the plan is on its way (`.loading`): the proposal is not there yet.
    func planInput(source: PlanSource) -> PlanInput? {
        guard let proposal else { return nil }
        let status: PlanEstimateStatus =
            switch estimateStatus {
            case .rough: .rough
            case .refining: .refining
            case .exact: .exact
            case .unavailable: .unavailable
            }
        let checked: PlanIntegrity =
            switch integrity {
            case .checking: .checking
            case .sound: .sound
            case .damaged(let parts): .damaged(parts)
            // the check itself failed: it says nothing about the file, Execution checks again (as `canSave`)
            case .unknown: .sound
            }
        return PlanInput(
            proposal: proposal, source: source, selection: selection, status: status, chosen: estimate,
            separate: separate, selected: selected, gross: gross, heuristic: heuristic ?? proposal.heuristic,
            integrity: checked, counts: counts, reasons: reasons, sheetNames: sheetNames, nameTicks: nameTicks,
            repaired: repaired)
    }

    /// What the section shows; nil while loading.
    func planScreen(source: PlanSource, language: ReportLanguage) -> PlanScreen? {
        planInput(source: source).map { PlanPresenter(language: language).screen($0) }
    }

    /// The checkboxes and the button answer only while the plan itself is on the screen.
    var isPlanActive: Bool {
        if case .plan = phase { true } else { false }
    }
}
