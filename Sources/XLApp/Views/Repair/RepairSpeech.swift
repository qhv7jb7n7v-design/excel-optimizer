import SwiftUI
import XLReport

/// What the repair says by itself, in both views: in the advanced one its step gives way to the report, so this
/// belongs to the window. The start of a repair and its error are said by the screen.
struct RepairSpeech: ViewModifier {
    enum Moment { case none, listing, choice, attention, cancelled, working, blocked, ready }

    let session: AnalysisSession
    let desk: SimpleDesk
    let mode: ViewMode

    func body(content: Content) -> some View {
        content.onChange(of: Self.moment(session, desk, mode)) { before, now in
            if let words = Self.words(from: before, to: now, session) { Announcement.post(words) }
        }
    }

    static func moment(_ session: AnalysisSession, _ desk: SimpleDesk, _ mode: ViewMode) -> Moment {
        guard let repair = session.repair else { return .none }
        // the report of the advanced view says the rest itself
        let isShown = mode == .simple || desk.isRepairOpen(in: session)
        switch repair.state {
        case .working: return .working
        case .repaired:
            guard let model = session.optimization else { return .none }
            // the figures are awaited by the step of the simple view, and by the total of the advanced one
            if mode == .simple, desk.step(of: model) == .repair { return .working }
            return model.isPlanActive ? .ready : .none
        case .listing: return isShown ? .listing : .none
        case .choosing:
            guard isShown else { return .none }
            return repair.wasCancelled ? .cancelled : repair.attention == nil ? .choice : .attention
        case .blocked: return isShown ? .blocked : .none
        case .failed: return .none
        }
    }

    static func words(from before: Moment, to now: Moment, _ session: AnalysisSession) -> String? {
        let localizer = Localizer(language: session.language)
        return switch now {
        case .cancelled where before == .working: localizer.t(.repairCancelled)
        case .choice where before == .listing: localizer.t(.repairTitle)
        case .blocked where before != .none: localizer.t(.repairCantTitle)
        case .ready where before == .working: localizer.t(.repairNotSaved)
        case .attention:
            session.repair.flatMap {
                ContentPresenter(language: session.language).attentionWords($0.input(fileName: "", causes: []))
            }
        case .none, .listing, .choice, .cancelled, .working, .blocked, .ready: nil
        }
    }
}
