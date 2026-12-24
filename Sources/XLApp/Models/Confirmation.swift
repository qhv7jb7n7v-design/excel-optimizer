import XLCore
import XLReport

// The confirmation sheet (design 2.7 §3.4): one checkbox for every confirmation the write needs. The words are
// ours; the number of sheets of `printerSettingsReset` comes from the change sets of the selected operations.

extension PlanProposal {
    /// What the write of `selection` needs: the confirmations of the format (a signature, whatever is selected)
    /// and those of the selected opportunities. Sorted. Passed to `execute(granted:)` when all are given.
    public func requiredConfirmations(for selection: Set<OpportunityID>) -> [WriteConfirmation] {
        var required = Set(confirmations)
        for opportunity in opportunities where selection.contains(opportunity.id) {
            required.formUnion(opportunity.confirmations)
        }
        return required.sorted()
    }

    /// The printer-settings parts the selection deletes: one part is one sheet (a shared target is refused by
    /// the module), so this is the "N sheets" of the warning.
    func printerSheetCount(for selection: Set<OpportunityID>) -> Int {
        opportunities.filter { selection.contains($0.id) && $0.confirmations.contains(.printerSettingsReset) }
            .reduce(0) { $0 + $1.changeSet.changes.count { $0.action == .delete } }
    }
}

public struct ConfirmationItem: Sendable, Equatable, Identifiable {
    public let confirmation: WriteConfirmation
    public let title: String
    public let text: String

    public var id: WriteConfirmation { confirmation }
}

public struct ConfirmationPresentation: Sendable, Equatable {
    /// In the order of `WriteConfirmation` (by name).
    public let items: [ConfirmationItem]
    /// What the search of names and links could not see; nothing to tick.
    public var warnings: [String] = []
    /// "The workbook may not open in Excel": a notice, nothing to tick.
    public var opening: OpeningWarning?

    /// Nothing to ask: the sheet is skipped.
    public var isEmpty: Bool { items.isEmpty }
    /// "Continue" is on when every checkbox is set.
    public func isComplete(granted: Set<WriteConfirmation>) -> Bool {
        items.allSatisfy { granted.contains($0.confirmation) }
    }
}

public struct ConfirmationPresenter: Sendable {
    let localizer: Localizer

    public init(language: ReportLanguage) {
        localizer = Localizer(language: language)
    }

    public func presentation(proposal: PlanProposal, selection: Set<OpportunityID>) -> ConfirmationPresentation {
        presentation(
            of: proposal.requiredConfirmations(for: selection), sheets: proposal.printerSheetCount(for: selection),
            warnings: warnings(of: proposal, selection: selection))
    }

    /// For a list the model already holds (`.confirming([...])`).
    public func presentation(
        of required: [WriteConfirmation], sheets: Int, warnings: [String] = [], opening: OpeningWarning? = nil
    ) -> ConfirmationPresentation {
        ConfirmationPresentation(
            items: Set(required).sorted().map { item($0, sheets: sheets) }, warnings: warnings, opening: opening)
    }

    /// The warnings of the modules whose operations are selected, each once.
    public func warnings(of proposal: PlanProposal, selection: Set<OpportunityID>) -> [String] {
        let modules = Set(proposal.opportunities.filter { selection.contains($0.id) }.map(\.module))
        let redaction = Redaction(profile: .interface, key: nil)
        var seen: Set<String> = []
        return proposal.findings
            .filter { PlanPresenter.isBookWarning($0) && PlanPresenter.isOf($0, modules) }
            .map { TextSafety.line(localizer.text($0.message, redaction: redaction)) }
            .filter { seen.insert($0).inserted }
    }

    func item(_ confirmation: WriteConfirmation, sheets: Int) -> ConfirmationItem {
        let (title, text) = keys(confirmation)
        return ConfirmationItem(
            confirmation: confirmation, title: localizer.string(title.rawValue),
            text: localizer.string(text.rawValue, [.integer(Int64(sheets))]))
    }

    /// No `default`: a new confirmation does not compile until it has words.
    private func keys(_ confirmation: WriteConfirmation) -> (title: UIKey, text: UIKey) {
        switch confirmation {
        case .signedPackage: (.optimizeConfirmSignedPackageTitle, .optimizeConfirmSignedPackageText)
        case .iterativeCalculation:
            (.optimizeConfirmIterativeCalculationTitle, .optimizeConfirmIterativeCalculationText)
        case .printerSettingsReset:
            (.optimizeConfirmPrinterSettingsResetTitle, .optimizeConfirmPrinterSettingsResetText)
        case .usedRangeChange:
            (.optimizeConfirmUsedRangeChangeTitle, .optimizeConfirmUsedRangeChangeText)
        case .futureInputFormat:
            (.optimizeConfirmFutureInputFormatTitle, .optimizeConfirmFutureInputFormatText)
        case .blankSheetFormats:
            (.optimizeConfirmBlankSheetFormatsTitle, .optimizeConfirmBlankSheetFormatsText)
        case .conditionalFormatMerge:
            (.optimizeConfirmConditionalFormatMergeTitle, .optimizeConfirmConditionalFormatMergeText)
        case .definedNameRemoval:
            (.optimizeConfirmDefinedNameRemovalTitle, .optimizeConfirmDefinedNameRemovalText)
        case .plainNameRemoval:
            (.optimizeConfirmPlainNameRemovalTitle, .optimizeConfirmPlainNameRemovalText)
        case .externalLinkRemoval:
            (.optimizeConfirmExternalLinkRemovalTitle, .optimizeConfirmExternalLinkRemovalText)
        case .macrosMayUseStyleNames:
            (.optimizeConfirmMacrosMayUseStyleNamesTitle, .optimizeConfirmMacrosMayUseStyleNamesText)
        case .namedStyleMerge:
            (.optimizeConfirmNamedStyleMergeTitle, .optimizeConfirmNamedStyleMergeText)
        }
    }

    /// The short form on a card of the plan: what is lost, one line. `nil` for a confirmation of the format.
    func warning(_ confirmation: WriteConfirmation, sheets: Int) -> String? {
        switch confirmation {
        case .signedPackage: nil
        case .iterativeCalculation: localizer.string(UIKey.optimizeWarnIterativeCalculation.rawValue)
        case .printerSettingsReset:
            localizer.string(UIKey.optimizeWarnPrinterSettingsReset.rawValue, [.integer(Int64(sheets))])
        case .usedRangeChange: localizer.string(UIKey.optimizeWarnUsedRangeChange.rawValue)
        case .futureInputFormat: localizer.string(UIKey.optimizeWarnFutureInputFormat.rawValue)
        case .blankSheetFormats: localizer.string(UIKey.optimizeWarnBlankSheetFormats.rawValue)
        case .conditionalFormatMerge: localizer.string(UIKey.optimizeWarnConditionalFormatMerge.rawValue)
        case .definedNameRemoval: localizer.string(UIKey.optimizeWarnDefinedNameRemoval.rawValue)
        case .plainNameRemoval: localizer.string(UIKey.optimizeWarnPlainNameRemoval.rawValue)
        case .externalLinkRemoval: localizer.string(UIKey.optimizeWarnExternalLinkRemoval.rawValue)
        case .macrosMayUseStyleNames: localizer.string(UIKey.optimizeWarnMacrosMayUseStyleNames.rawValue)
        case .namedStyleMerge: localizer.string(UIKey.optimizeWarnNamedStyleMerge.rawValue)
        }
    }
}
