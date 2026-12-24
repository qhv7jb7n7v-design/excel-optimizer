import Foundation
import SwiftUI
import XLReport

// What VoiceOver is told in the optimization (design 2.7 §7): the words are built here, apart from SwiftUI, so
// that tests can read them; `Announcement.post` speaks them.

/// The phase of the model without its payload: a change of progress is not a change of the screen.
enum OptimizeStage: Equatable {
    case loading, unavailable, plan, confirming, choosingTarget, writing, result, nothingToOptimize, failed
}

extension OptimizationModel.Phase {
    var stage: OptimizeStage {
        switch self {
        case .loading: .loading
        case .unavailable: .unavailable
        case .plan: .plan
        case .confirming: .confirming
        case .choosingTarget: .choosingTarget
        case .writing: .writing
        case .result: .result
        case .nothingToOptimize: .nothingToOptimize
        case .failed: .failed
        }
    }
}

enum OptimizeAnnouncement {
    /// The words for the moment a phase begins; nil where the screen speaks for itself (the plan, the sheet, the
    /// panel). A write, its end and its error have no key press behind them, so they are said.
    static func words(for phase: OptimizationModel.Phase, language: ReportLanguage) -> String? {
        let localizer = Localizer(language: language)
        switch phase {
        case .writing:
            return localizer.t(.optimizeAnnounceWriting)
        case .result(let report):
            return ResultPresenter(language: language).screen(report, outcome: .saved, plan: nil).spoken
        case .nothingToOptimize(let report):
            return ResultPresenter(language: language).screen(report, outcome: .nothingToOptimize, plan: nil).spoken
        case .failed(let failure):
            let presentation = ExecutionFailurePresenter(language: language).presentation(failure)
            return [presentation.title, presentation.body, presentation.assurance].map(sentence).joined(separator: " ")
        case .loading, .unavailable, .plan, .confirming, .choosingTarget:
            return nil
        }
    }

    /// The total, said when the figure becomes exact; nil while it is still a guess.
    static func exactTotal(of screen: PlanScreen?) -> String? {
        guard let total = screen?.total, total.status == .exact else { return nil }
        return OptimizeSpeech.plain(total.spoken)
    }

    private static func sentence(_ words: String) -> String {
        words.hasSuffix(".") ? words : words + "."
    }
}

/// Clicks come fast and each one ends in an exact figure: the speech is not to drown in them (design 2.7 §7).
struct AnnouncementThrottle {
    var interval: TimeInterval = 2
    private var last: Date?

    mutating func allows(at now: Date = Date()) -> Bool {
        if let last, now.timeIntervalSince(last) < interval { return false }
        last = now
        return true
    }
}

/// A reference, not state: asking it must not redraw the view.
@MainActor
final class ThrottleBox {
    var throttle = AnnouncementThrottle()
}

/// The words VoiceOver gets where what is drawn would not read well (design 2.7 §7, design 3.2 §7).
enum OptimizeSpeech {
    /// The label of a card, its one stop: the name, the risk, what goes and what will be lost. An operation counted
    /// in things is said as "was N, will be M" in place of the short figure, so that nothing is heard twice.
    static func card(_ card: PlanCard, counts planned: [String], text: ReportText) -> String {
        var words = card.spoken
        if !planned.isEmpty {
            words = text.localizer.string(
                UIKey.optimizeCardSpoken.rawValue,
                [
                    .literal(card.title), .literal(card.riskLabel),
                    .literal(planned.joined(separator: ". ")),
                ])
            if let detail = card.detail { words += ". " + detail }
            for note in card.notes { words += ". " + note }
            if let warning = card.warning { words += ". " + warning }
        }
        return plain(words)
    }

    /// What will happen, and the code that the disclosure under the card shows: it is not a stop of its own.
    static func hint(_ card: PlanCard, text: ReportText) -> String {
        let names = card.allSheets.isEmpty ? nil : card.allSheets.joined(separator: ", ") + "."
        return [card.summary, names, "\(text(.findingsCode)): \(card.code)"].compactMap { $0 }
            .joined(separator: " ")
    }

    /// A line of the total with a figure that is still a guess: the word for it, not the name of the sign.
    static func alone(_ words: String, text: ReportText) -> String {
        plain(words.replacingOccurrences(of: "≈\u{A0}", with: text(.optimizeStatusRough) + " "))
    }

    /// Without the signs that are drawn for the eye and read by their names: "≈", "✓", "⚠" and the arrow between
    /// two sizes. Where the guess matters, the words around it say so.
    static func plain(_ words: String) -> String {
        var words = words
        for sign in ["≈\u{A0}", "✓ ", "⚠ ", "⚠\u{A0}"] { words = words.replacingOccurrences(of: sign, with: "") }
        return words.replacingOccurrences(of: " → ", with: ", ")
    }
}
