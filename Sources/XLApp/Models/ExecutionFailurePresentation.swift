import Foundation
import XLCore
import XLReport

// Why a write ended without a copy, in words (design 2.7 §3.7). One place, an exhaustive `switch` over
// `ExecutionError` without `default`: a new case does not compile until it has its words.

public struct ExecutionFailurePresentation: Sendable, Equatable {
    /// What the button does.
    public enum Action: Sendable, Equatable {
        /// Back to the plan.
        case backToPlan
        /// The save panel again.
        case chooseTargetAgain
        /// Analyze the same file again.
        case reopenSource
        /// The sheet of confirmations again (a program error).
        case confirmAgain
    }

    /// Another copy after a check refused this one (О-5): a new write from the source with the full L1 and L2, begun by
    /// the user and never by the program. `action` stays the way back.
    public enum Retry: Sendable, Equatable {
        /// The one operation the difference may come from: the ids to leave out (the groups of names are one operation).
        case without([OpportunityID])
        /// None, several, or a retry that was refused too.
        case compressionOnly

        /// What to write, out of what was selected.
        public func selection(from selected: Set<OpportunityID>) -> Set<OpportunityID> {
            switch self {
            case .without(let ids): selected.subtracting(ids)
            case .compressionOnly: ExecutionFailurePresentation.compression
            }
        }
    }

    /// PKG-001 changes no content.
    static let compression: Set<OpportunityID> = [OpportunityID(rawValue: "PKG-001")]

    public let title: String
    public let body: String
    /// "The original file is not changed. The copy is not saved." The first sentence is always there.
    public let assurance: String
    /// On disclosure: the reasons, the parts, the failed checks, the system's own words.
    public let details: [String]
    /// "Details": the title of the disclosure.
    public let detailsTitle: String
    public let action: Action
    public let actionLabel: String
    /// The titles of the cards of the operations L2 suspects; empty if it names none. Only a hint: say "may".
    public let suspectTitles: [String]
    /// nil: another selection would not help, or only the compression was selected.
    public let retry: Retry?
    /// For VoiceOver.
    public let spoken: String
}

public struct ExecutionFailurePresenter: Sendable {
    private let localizer: Localizer
    private let wording: ResultWording
    private let titles: PlanPresenter

    public init(language: ReportLanguage) {
        localizer = Localizer(language: language)
        wording = ResultWording(language: language)
        titles = PlanPresenter(language: language)
    }

    /// - Parameters:
    ///   - selected: what the refused copy was made with; nil: not known.
    ///   - isRetry: this copy was itself a `retry`. No second operation is guessed at: the compression is left.
    public func presentation(
        _ failure: OptimizeFailure, selected: Set<OpportunityID>? = nil, isRetry: Bool = false
    ) -> ExecutionFailurePresentation {
        switch failure {
        case .execution(let error): presentation(error: error, selected: selected, isRetry: isRetry)
        case .targetExtension:
            make("title.target", "targetExtension", action: .chooseTargetAgain)
        case .targetIsSource:
            make("title.target", "targetIsSource", action: .chooseTargetAgain)
        }
    }

    public func presentation(
        error: ExecutionError, selected: Set<OpportunityID>? = nil, isRetry: Bool = false
    ) -> ExecutionFailurePresentation {
        switch error {
        case .blocked(let blockers):
            make(
                "title.blocked", "blocked", action: .backToPlan,
                details: blockers.map { localizer.string("md.blocker.\($0.rawValue)") })
        case .confirmationMissing:
            make("title.confirmation", "confirmation", action: .confirmAgain)
        case .plan(let problem):
            make("title.internal", "internal", action: .backToPlan, details: [technical(problem)])
        case .targetIsSource:
            make("title.target", "targetIsSource", action: .chooseTargetAgain)
        case .targetNotRegularFile:
            make("title.target", "targetNotRegularFile", action: .chooseTargetAgain)
        case .targetExists:
            make("title.target", "targetExists", action: .chooseTargetAgain)
        case .diskFull(let needed, let available):
            make(
                "title.write", "diskFull", action: .chooseTargetAgain,
                arguments: [.literal(localizer.byteCount(needed)), .literal(localizer.byteCount(available))])
        case .io(let code):
            make(
                "title.write", "io", action: .backToPlan,
                details: [
                    localizer.string(
                        UIKey.optimizeFailureDetailErrno.rawValue,
                        [.integer(Int64(code)), .literal(String(cString: strerror(code)))])
                ])
        case .sourceChanged:
            make("title.sourceChanged", "sourceChanged", action: .reopenSource)
        case .validationFailed(let report) where Self.onlyTheSourceChanged(report):
            // the book was rewritten in place after the check: not a fault of the program (design 2.7 §3.7)
            make("title.sourceChanged", "sourceChanged", action: .reopenSource)
        case .validationFailed(let report):
            make(
                "title.validation", "validation", action: .backToPlan,
                details: report.failures.map(wording.line),
                // L1 speaks of the package as a whole: no operation is named
                retry: retry(suspects: [], selected: selected, isRetry: isRetry))
        case .semanticsChanged(let report):
            make(
                "title.semantics", "semantics", action: .backToPlan, details: lines(report),
                suspects: report.suspects,
                retry: retry(suspects: report.suspects, selected: selected, isRetry: isRetry))
        case .cancelled:
            make("title.cancelled", "cancelled", action: .backToPlan)
        case .sourceNotWritable:
            make("title.internal", "internal", action: .backToPlan)
        case .partNotInSource(let part):
            make("title.internal", "internal", action: .backToPlan, details: [partLine(part)])
        case .sourcePartUnreadable(let part):
            make("title.unreadable", "sourcePartUnreadable", action: .backToPlan, details: [partLine(part)])
        case .replacementDirectoryUnavailable:
            make("title.write", "replacementDirectoryUnavailable", action: .chooseTargetAgain)
        case .unwritable(let reason):
            make("title.internal", "internal", action: .backToPlan, details: [technical(reason)])
        case .nothingToGain:
            make("title.nothing", "nothing", action: .backToPlan, copyNotSaved: false)
        case .rewriteLengthChanged(let part):
            make("title.internal", "rewrite", action: .backToPlan, details: [partLine(part)])
        case .rewriteFailed(let part, let problem):
            make("title.internal", "rewrite", action: .backToPlan, details: [partLine(part), technical(problem)])
        case .auditFailed(let failures):
            make(
                "title.internal", "rewrite", action: .backToPlan,
                details: failures.map { failure in
                    localizer.string(
                        UIKey.optimizeFailureDetailAudit.rawValue,
                        [
                            .literal(TextSafety.line(failure.code)),
                            .literal(failure.part.map { TextSafety.line($0.rawValue) } ?? "—"),
                            .integer(Int64(failure.count)),
                        ])
                })
        }
    }

    // MARK: Pieces

    /// Every failed check says that the source is not the one that was opened (L1-8 and a source that cannot be
    /// read any more), and no other check failed: the result is not at fault.
    private static func onlyTheSourceChanged(_ report: L1Report) -> Bool {
        !report.failures.isEmpty
            && report.failures.allSatisfy { failure in
                switch (failure.check, failure.reason) {
                case (.sourceUnchanged, .digestDiffers), (.sourceUnchanged, .sourceUnavailable),
                    (.packageReadable, .sourceUnavailable):
                    true
                default: false
                }
            }
    }

    private func retry(
        suspects: [OpportunityID], selected: Set<OpportunityID>?, isRetry: Bool
    ) -> ExecutionFailurePresentation.Retry? {
        let compression = ExecutionFailurePresentation.compression
        if let selected, selected.isSubset(of: compression) { return nil }
        guard !isRetry, Set(suspects.map(card)).count == 1, selected?.subtracting(suspects).isEmpty != true else {
            return .compressionOnly
        }
        return .without(suspects)
    }

    /// The groups of names have one card.
    private func card(_ id: OpportunityID) -> OpportunityID {
        id.module.rawValue == NameCardID.card.rawValue ? NameCardID.card : id
    }

    private func cardTitle(_ card: OpportunityID) -> String {
        card == NameCardID.card ? localizer.string(UIKey.optimizeNamesTitle.rawValue) : titles.cardTitle(card)
    }

    private func make(
        _ title: String, _ body: String, action: ExecutionFailurePresentation.Action, details: [String] = [],
        arguments: [TextArgument] = [], copyNotSaved: Bool = true, suspects: [OpportunityID] = [],
        retry: ExecutionFailurePresentation.Retry? = nil
    ) -> ExecutionFailurePresentation {
        let titleText = localizer.string("ui.optimize.failure." + title)
        let bodyText = localizer.string("ui.optimize.failure." + body, arguments)
        var assurance = localizer.string(UIKey.optimizeFailureAssuranceSourceUnchanged.rawValue)
        if copyNotSaved {
            assurance += " " + localizer.string(UIKey.optimizeFailureAssuranceCopyNotSaved.rawValue)
        }
        let label: UIKey =
            switch action {
            case .backToPlan: .optimizeFailureActionToPlan
            case .chooseTargetAgain: .optimizeFailureActionChooseTarget
            case .reopenSource: .optimizeFailureActionReopen
            case .confirmAgain: .optimizeFailureActionConfirm
            }
        return ExecutionFailurePresentation(
            title: titleText, body: bodyText, assurance: assurance, details: details,
            detailsTitle: localizer.string("ui.optimize.failure.details"), action: action,
            actionLabel: localizer.string(label.rawValue),
            suspectTitles: Set(suspects.map(card)).sorted().map(cardTitle), retry: retry,
            spoken: [titleText, bodyText, assurance].joined(separator: " "))
    }

    /// "xl/worksheets/sheet1.xml, row 12: values and formulas": where and what, never the content. A long list
    /// ends with the number of the rest.
    private func lines(_ report: L2Report) -> [String] {
        let shown = report.differences.prefix(20).map { difference in
            let part = TextArgument.literal(TextSafety.line(difference.part.rawValue))
            let check = TextArgument.literal(localizer.string("ui.optimize.l2.\(difference.check.rawValue)"))
            guard let row = difference.row else {
                return localizer.string(UIKey.optimizeFailureDetailCheck.rawValue, [part, check])
            }
            return localizer.string(
                UIKey.optimizeFailureDetailRow.rawValue, [part, .integer(Int64(row)), check])
        }
        let rest = report.differenceCount - shown.count
        guard rest > 0 else { return shown }
        return shown + [localizer.string(UIKey.optimizeFailureDetailMore.rawValue, [.integer(Int64(rest))])]
    }

    private func partLine(_ part: PartName) -> String {
        localizer.string(UIKey.optimizeFailureDetailPart.rawValue, [.literal(TextSafety.line(part.rawValue))])
    }

    private func technical(_ value: some Any) -> String {
        localizer.string(
            UIKey.optimizeFailureDetailTechnical.rawValue, [.literal(TextSafety.line(String(describing: value)))])
    }
}
