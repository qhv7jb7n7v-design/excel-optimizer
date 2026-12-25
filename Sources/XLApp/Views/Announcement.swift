import SwiftUI
import XLReport

/// What VoiceOver says when an analysis ends (design 1.7 §2).
enum Announcement {
    /// Nil while there is nothing to report: an empty window or a running analysis.
    static func words(
        for state: AnalysisSession.State, openedFirstOf: Int?, refused: IntakeNotice? = nil,
        hasRepair: Bool = false, localizer: Localizer
    ) -> String? {
        if let refused { return IntakeText(localizer: localizer).notice(refused) }
        switch state {
        case .empty, .analyzing:
            return nil
        case .notice(let notice):
            return IntakeText(localizer: localizer).notice(notice)
        case .report(let result):
            let policy = result.snapshot.policy
            let verdict = VerdictPresentation(
                policy: hasRepair ? policy.repairable ?? policy : policy, localizer: localizer)
            var sentences = [
                localizer.t(.analyzeFinished),
                TextSafety.line(result.file.name.value),
                localizer.t(.a11yVerdict, [.literal(verdict.title)]),
            ]
            if let openedFirstOf {
                sentences.append(IntakeText(localizer: localizer).openedFirst(of: openedFirstOf))
            }
            return sentences.map(sentence).joined(separator: " ")
        }
    }

    private static func sentence(_ words: String) -> String {
        words.hasSuffix(".") ? words : words + "."
    }

    /// High priority: the change of the screen would otherwise cut the words off.
    @MainActor static func post(_ words: String) {
        var spoken = AttributedString(words)
        spoken.accessibilitySpeechAnnouncementPriority = .high
        AccessibilityNotification.Announcement(spoken).post()
    }
}
