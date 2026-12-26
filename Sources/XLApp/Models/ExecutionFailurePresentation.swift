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
        /// To the checkboxes of the repair.
        case repairAgain
    }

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
    /// For VoiceOver.
    public let spoken: String
}

public struct ExecutionFailurePresenter: Sendable {
    private let localizer: Localizer
    private let wording: ResultWording
    private let mode: ContentMode

    /// `mode`: what the workbook went through before the copy; only for a corrected file that is gone.
    public init(language: ReportLanguage, mode: ContentMode = .repair) {
        self.mode = mode
        localizer = Localizer(language: language)
        wording = ResultWording(language: language)
    }

    /// What else to offer after a failed check is decided by `SimpleFlow.retry`.
    public func presentation(_ failure: OptimizeFailure) -> ExecutionFailurePresentation {
        switch failure {
        case .execution(let error): presentation(error: error)
        case .targetExtension:
            make("title.target", "targetExtension", action: .chooseTargetAgain)
        case .targetIsSource:
            make("title.target", "targetIsSource", action: .chooseTargetAgain)
        case .repairedFileGone:
            make("title.repairedGone", "repairedGone", action: .repairAgain)
        }
    }

    public func presentation(error: ExecutionError) -> ExecutionFailurePresentation {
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
                details: report.failures.map(wording.line))
        case .semanticsChanged(let report):
            make("title.semantics", "semantics", action: .backToPlan, details: lines(report))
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
            // the diagnosis of the copy of a corrected workbook: nothing else in the app has an audit
            make(
                "title.validation",
                failures.allSatisfy { if case .unreadable = $0.resultAudit { true } else { false } }
                    ? "auditUnchecked" : "auditRemains",
                action: .backToPlan,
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

    private func make(
        _ title: String, _ body: String, action: ExecutionFailurePresentation.Action, details: [String] = [],
        arguments: [TextArgument] = [], copyNotSaved: Bool = true
    ) -> ExecutionFailurePresentation {
        let isAdapted = action == .repairAgain && mode == .adapt
        let titleText =
            isAdapted ? localizer.t(.googleFailedGoneTitle) : localizer.string("ui.optimize.failure." + title)
        let bodyText =
            isAdapted ? localizer.t(.googleFailedGone) : localizer.string("ui.optimize.failure." + body, arguments)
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
            case .repairAgain: isAdapted ? .googleStart : .repairStart
            }
        return ExecutionFailurePresentation(
            title: titleText, body: bodyText, assurance: assurance, details: details,
            detailsTitle: localizer.string("ui.optimize.failure.details"), action: action,
            actionLabel: localizer.string(label.rawValue),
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
