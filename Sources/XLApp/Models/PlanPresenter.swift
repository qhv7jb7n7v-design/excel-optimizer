import XLCore
import XLModules
import XLReport

/// Turns the state of the optimization model into what the plan shows (design 2.7 §3.3). Names and parts are as
/// they are (profile `interface`, memory only); text from the file still can't break a line.
public struct PlanPresenter: Sendable {
    let localizer: Localizer
    private let confirmations: ConfirmationPresenter
    private let redaction = Redaction(profile: .interface, key: nil)

    public init(language: ReportLanguage) {
        localizer = Localizer(language: language)
        confirmations = ConfirmationPresenter(language: language)
    }

    /// The operations whose dry run alone takes no byte off: no checkbox, out of the selection. A tidy operation is
    /// never measured alone, so it is never among them.
    public static func notOffered(_ separate: [OpportunityID: PlanSeparate]) -> Set<OpportunityID> {
        Set(separate.filter { $0.value.isMeasured && $0.value.bytes == 0 }.keys)
    }

    public func screen(_ input: PlanInput) -> PlanScreen {
        let proposal = input.proposal
        let hidden = Self.notOffered(input.separate)
        let selection = input.selection.subtracting(hidden)
        let status = effectiveStatus(input, selection: selection)

        let isDamaged: Bool
        switch input.integrity {
        case .damaged: isDamaged = true
        case .checking, .sound: isDamaged = false
        }
        let isChecking = input.integrity == .checking
        let writable = proposal.canWrite

        var banners: [PlanBanner] = []
        if case .damaged(let parts) = input.integrity {
            banners.append(damaged(parts))
        }
        if !proposal.failedModules.isEmpty, !proposal.opportunities.isEmpty {
            banners.append(
                PlanBanner(
                    kind: .warning,
                    text: localizer.string(
                        UIKey.optimizeBannerModuleFailed.rawValue,
                        [.literal(proposal.failedModules.map { safe($0.rawValue) }.joined(separator: ", "))]),
                    details: []))
        }

        let cards = proposal.opportunities
            .filter { !hidden.contains($0.id) }
            .map { card($0, input: input, selection: selection, status: status, locked: isDamaged || isChecking) }
            .sorted(by: Self.ordered(separate: input.separate))
        let total = writable ? totalLine(input, selection: selection, status: status) : nil
        let (canSave, hint) = saveState(
            input, selection: selection, status: status, damaged: isDamaged, checking: isChecking)

        let risk = writable ? cards.filter(\.isSelected).map(\.risk).max() : nil
        let signed = proposal.confirmations.contains(.signedPackage)
        return PlanScreen(
            availability: writable ? .plan : .unavailable(unavailable(proposal)),
            sourceLine: sourceLine(input.source),
            banners: banners,
            signedNote: signed && writable ? localizer.string(UIKey.optimizeSignedNote.rawValue) : nil,
            cards: writable ? cards : [],
            notOffered: writable ? notOffered(input, hidden: hidden) : [],
            notDone: notDone(proposal.findings + reasons(input, selection: selection)),
            total: total,
            risk: risk,
            riskText: risk.map {
                localizer.string(
                    UIKey.optimizeSelectionRisk.rawValue,
                    [.literal(localizer.string("ui.optimize.risk.\($0.rawValue)"))])
            },
            isLocked: isDamaged || isChecking || !writable,
            canSave: writable && canSave,
            saveHint: writable ? hint : nil)
    }

    /// The reasons of the analysis as this selection leaves them: a sheet without data that is going to be
    /// cleared is not among what will not be done.
    private func reasons(_ input: PlanInput, selection: Set<OpportunityID>) -> [Finding] {
        OptimizationCounts.findings(input.reasons, selected: selection, of: input.proposal.opportunities)
            .filter { $0.code.rawValue != "RANGE-001.noDataCleared" && !input.proposal.findings.contains($0) }
    }

    // MARK: Cards

    /// By risk, then by the saving alone (larger first), then by id: the order does not jump when the selection
    /// changes.
    private static func ordered(separate: [OpportunityID: PlanSeparate]) -> (PlanCard, PlanCard) -> Bool {
        { lhs, rhs in
            if lhs.risk != rhs.risk { return lhs.risk < rhs.risk }
            let left = separate[lhs.id]?.bytes ?? 0
            let right = separate[rhs.id]?.bytes ?? 0
            if left != right { return left > right }
            return lhs.id < rhs.id
        }
    }

    private func card(
        _ opportunity: OptimizationOpportunity, input: PlanInput, selection: Set<OpportunityID>,
        status: PlanEstimateStatus, locked: Bool
    ) -> PlanCard {
        let selected = selection.contains(opportunity.id)
        let title = opportunityName(opportunity.id)
        let risk = localizer.string("ui.optimize.risk.\(opportunity.risk.rawValue)")
        let counts = input.counts[opportunity.id] ?? []
        let sized = cardFigure(opportunity, input: input, selected: selected, status: status)
        // a tidy operation is measured in things: they come first, the bytes under them
        // the plan alone says what goes, so the card has a number even when the analysis gave no "was N"
        let removed = OptimizationCounts.removed(by: opportunity)
        let counted = opportunity.benefit == .tidy && !removed.isEmpty
        let figure = counted ? countFigure(removed, counts, ifSelected: !selected) : sized
        let detail = counted ? sizeChange(sized) : cells(opportunity)
        let sheets = input.proposal.printerSheetCount(for: [opportunity.id])
        let warnings = opportunity.confirmations.compactMap { confirmations.warning($0, sheets: sheets) }
        let state = localizer.string(
            (selected ? UIKey.optimizeCardSelected : UIKey.optimizeCardNotSelected).rawValue)
        let warning = warnings.isEmpty ? nil : warnings.joined(separator: " ")
        var spoken = localizer.string(
            UIKey.optimizeCardSpoken.rawValue, [.literal(title), .literal(risk), .literal(figure.spoken)])
        if let detail { spoken += ". " + detail }
        let names = sheetNames(opportunity, input)
        let sheetLine = sheetLine(names)
        if let sheetLine { spoken += ". " + sheetLine }
        if let warning { spoken += ". " + warning }
        return PlanCard(
            id: opportunity.id, title: title, summary: summary(opportunity.id), risk: opportunity.risk,
            riskLabel: risk, isSelected: selected, isEnabled: !locked, figure: figure, detail: detail,
            counts: counts, warning: warning, sheets: sheetLine,
            allSheets: names.count > Self.namedSheets ? names : [],
            code: safe(opportunity.id.rawValue), spoken: spoken, spokenState: state)
    }

    /// Longer lists are folded: the first names on the card, all of them in the details.
    private static let namedSheets = 3

    /// The sheets of the operation that clears sheets without data, by name, in the order of the plan.
    private func sheetNames(_ opportunity: OptimizationOpportunity, _ input: PlanInput) -> [String] {
        guard opportunity.id == RangeTrimOptimizer.noDataID else { return [] }
        return opportunity.changeSet.changes.map { safe(input.sheetNames[$0.part] ?? $0.part.rawValue) }
    }

    /// "Sheets: “Form”, “List”, “Order” and 2 more"
    func sheetLine(_ names: [String]) -> String? {
        guard !names.isEmpty else { return nil }
        let quoted = names.prefix(Self.namedSheets)
            .map { localizer.language == .ru ? "«\($0)»" : "“\($0)”" }.joined(separator: ", ")
        let more = names.count - Self.namedSheets
        return more > 0
            ? localizer.string(
                UIKey.optimizeCardSheetsMore.rawValue, [.literal(quoted), .literal(localizer.integer(Int64(more)))])
            : localizer.string(UIKey.optimizeCardSheets.rawValue, [.literal(quoted)])
    }

    /// Selected: its share of the estimate of this selection. Otherwise what it saves alone, "if selected" for an
    /// unchecked card. Before any dry run, the optimizer's own guess, "≈".
    private func cardFigure(
        _ opportunity: OptimizationOpportunity, input: PlanInput, selected: Bool, status: PlanEstimateStatus
    ) -> PlanFigure {
        let id = opportunity.id
        if selected, status == .exact, let share = input.chosen?.savings.first(where: { $0.id == id }) {
            return makeFigure(share.bytes, approximate: false, ifSelected: false)
        }
        if !selected, let alone = input.separate[id] {
            return makeFigure(alone.bytes, approximate: alone.isApproximate, ifSelected: true)
        }
        if let guess = opportunity.heuristic {
            return makeFigure(max(0, guess.bytes), approximate: true, ifSelected: !selected)
        }
        return PlanFigure(
            text: "—", bytes: nil, isApproximate: false, isIfSelected: !selected,
            spoken: localizer.string(UIKey.optimizeFigureSpokenNone.rawValue))
    }

    /// "rows: 20, column groups: 1"; "rules: 8 → 3", or the rules that go when the analysis did not count them.
    private func countFigure(
        _ removed: [OptimizationCounts.Removed], _ counts: [OptimizationCount], ifSelected: Bool
    ) -> PlanFigure {
        let text = removed.map { item in
            let number = TextArgument.literal(localizer.integer(item.number))
            switch item.what {
            case .rows: return localizer.string(UIKey.optimizeFigureRows.rawValue, [number])
            case .columns: return localizer.string(UIKey.optimizeFigureColumns.rawValue, [number])
            case .rules:
                guard let count = counts.first(where: { $0.what == .rules }) else {
                    return localizer.string(UIKey.optimizeFigureRulesRemoved.rawValue, [number])
                }
                return localizer.string(
                    UIKey.optimizeFigureRules.rawValue,
                    [.literal(localizer.integer(count.before)), .literal(localizer.integer(count.after))])
            }
        }.joined(separator: ", ")
        return PlanFigure(
            text: text, bytes: nil, isApproximate: false, isIfSelected: ifSelected, spoken: text)
    }

    /// What a tidy operation does to the size of the file.
    private func sizeChange(_ figure: PlanFigure) -> String? {
        guard let bytes = figure.bytes else { return nil }
        let prefix = figure.isApproximate ? "≈\u{A0}" : ""
        if bytes == 0 { return localizer.string(UIKey.optimizeCardSizeSame.rawValue) }
        let key: UIKey = bytes > 0 ? .optimizeCardSizeSmaller : .optimizeCardSizeLarger
        return localizer.string(key.rawValue, [.literal(prefix + localizer.byteCount(abs(bytes)))])
    }

    /// "cells: 41, sheets: 2" of RANGE-001, from its plan.
    private func cells(_ opportunity: OptimizationOpportunity) -> String? {
        var cells: Int64 = 0
        var sheets = 0
        for change in opportunity.changeSet.changes {
            guard case .editSheet(let edit) = change.action, let trim = edit.cells else { continue }
            cells += trim.expected.cells
            sheets += 1
        }
        guard cells > 0 else { return nil }
        return localizer.string(
            UIKey.optimizeCardCells.rawValue,
            [.literal(localizer.integer(cells)), .literal(localizer.integer(Int64(sheets)))])
    }

    private func makeFigure(_ bytes: Int64, approximate: Bool, ifSelected: Bool) -> PlanFigure {
        let text = (approximate ? "≈\u{A0}" : "") + signed(saving: bytes)
        let amount = localizer.byteCount(abs(bytes))
        let key: UIKey =
            switch (approximate, ifSelected) {
            case (false, false): .optimizeFigureSpokenSaves
            case (true, false): .optimizeFigureSpokenRough
            case (false, true): .optimizeFigureSpokenIfSelected
            case (true, true): .optimizeFigureSpokenIfSelectedRough
            }
        return PlanFigure(
            text: text, bytes: bytes, isApproximate: approximate, isIfSelected: ifSelected,
            spoken: localizer.string(key.rawValue, [.literal(amount)]))
    }

    /// "−2.9 MB" for a saving, "+1.0 KB" for a result that grew.
    private func signed(saving bytes: Int64) -> String {
        (bytes > 0 ? "\u{2212}" : bytes < 0 ? "+" : "") + localizer.byteCount(abs(bytes))
    }

    private func opportunityName(_ id: OpportunityID) -> String {
        let key = "md.optimize.opname.\(id.rawValue)"
        return localizer.hasText(for: key) ? localizer.string(key) : safe(id.rawValue)
    }

    /// A line for the card; none for an operation of a later release.
    private func summary(_ id: OpportunityID) -> String? {
        let key: UIKey? =
            switch id.rawValue {
            case "PKG-001": .optimizeOpPkg001Summary
            case "PKG-003": .optimizeOpPkg003Summary
            case "META-001.thumbnail": .optimizeOpMeta001ThumbnailSummary
            case "META-001.printerSettings": .optimizeOpMeta001PrinterSettingsSummary
            case "RANGE-001": .optimizeOpRange001Summary
            case "RANGE-001.noData": .optimizeOpRange001NoDataSummary
            case "RANGE-002": .optimizeOpRange002Summary
            case "RANGE-003": .optimizeOpRange003Summary
            default: nil
            }
        return key.map { localizer.string($0.rawValue) }
    }

    // MARK: Total

    /// An exact figure only for the estimate of this very selection; a stale one counts as "refining".
    private func effectiveStatus(_ input: PlanInput, selection: Set<OpportunityID>) -> PlanEstimateStatus {
        guard input.status == .exact else { return input.status }
        guard let chosen = input.chosen, Set(chosen.selected) == selection else { return .refining }
        return .exact
    }

    private func totalLine(
        _ input: PlanInput, selection: Set<OpportunityID>, status: PlanEstimateStatus
    ) -> PlanTotal? {
        guard !selection.isEmpty else { return nil }
        let exact = status == .exact ? input.chosen : nil
        guard let sourceSize = exact?.sourceSize ?? input.source.size else { return nil }
        let result: Int64
        if let exact {
            result = exact.resultSize
        } else {
            result = sourceSize - min(max(0, input.heuristic.bytes), sourceSize)
        }
        let approximate = exact == nil
        let saved = sourceSize - result
        let statusKey: UIKey =
            switch status {
            case .rough: .optimizeStatusRough
            case .refining: .optimizeStatusRefining
            case .exact: .optimizeStatusExact
            case .unavailable: .optimizeStatusUnavailable
            }
        let prefix = approximate ? "≈\u{A0}" : ""
        let sizes = localizer.byteCount(sourceSize) + " → " + prefix + localizer.byteCount(result)
        let savedText = prefix + signed(saving: saved) + " (" + percent(saved, of: sourceSize) + ")"
        let overhead = exact.flatMap { $0.overhead == 0 ? nil : $0 }.map {
            localizer.string(UIKey.optimizeTotalOverhead.rawValue, [.literal(localizer.byteCount($0.overhead))])
        }
        let statusText = localizer.string(statusKey.rawValue)
        func line(_ key: UIKey, _ amount: PlanAmount) -> String {
            let guess = amount.isApproximate ? "≈\u{A0}" : ""
            return localizer.string(key.rawValue, [.literal(guess + signed(saving: amount.bytes))])
        }
        // two operations on one sheet share a part of the saving
        let shares = exact?.savings.reduce(Int64(0)) { $0 + max(0, $1.bytes) }
        var sharedNote: String?
        if selection.count > 1, let shares, let alone = input.selected, !alone.isApproximate, alone.bytes > shares {
            sharedNote = localizer.string(
                UIKey.optimizeTotalShared.rawValue, [.literal(localizer.byteCount(alone.bytes))])
        }
        return PlanTotal(
            status: status, sourceSize: sourceSize, resultSize: result, sizesText: sizes, savedText: savedText,
            statusText: statusText, overheadText: overhead,
            selectedText: input.selected.map { line(.optimizeTotalSelected, $0) },
            grossText: input.gross.map { line(.optimizeTotalGross, $0) }, sharedNote: sharedNote,
            spoken: localizer.string(
                UIKey.optimizeTotalSpoken.rawValue,
                [.literal(sizes), .literal(savedText), .literal(statusText)]))
    }

    /// Whole percent of the source with a sign; less than one percent is "< 1 %".
    private func percent(_ saved: Int64, of whole: Int64) -> String {
        let space = localizer.language == .ru ? "\u{A0}%" : "%"
        guard saved != 0, whole > 0 else { return "0" + space }
        var rounded = (abs(saved) * 100 + whole / 2) / whole
        // 100 % is the whole file; a copy is never empty
        if saved > 0, saved < whole { rounded = min(rounded, 99) }
        if rounded < 1 { return "<\u{A0}1" + space }
        return (saved > 0 ? "\u{2212}" : "+") + "\(rounded)" + space
    }

    // MARK: Save button

    private func saveState(
        _ input: PlanInput, selection: Set<OpportunityID>, status: PlanEstimateStatus, damaged: Bool,
        checking: Bool
    ) -> (Bool, String?) {
        if damaged { return (false, nil) }  // the banner says it
        if checking { return (false, localizer.string(UIKey.optimizeHintChecking.rawValue)) }
        if selection.isEmpty { return (false, localizer.string(UIKey.optimizeHintNothingSelected.rawValue)) }
        if status == .exact, let chosen = input.chosen, !chosen.isWorthWriting {
            return (false, localizer.string(UIKey.optimizeHintNothingToOptimize.rawValue))
        }
        return (true, nil)
    }

    // MARK: Banners and notes

    private func damaged(_ parts: [PartName]) -> PlanBanner {
        PlanBanner(
            kind: .error,
            // Execution says that a checksum is wrong, not of which part
            text: parts.isEmpty
                ? localizer.string(UIKey.optimizeBannerDamagedUnknown.rawValue)
                : localizer.string(UIKey.optimizeBannerDamaged.rawValue, [.integer(Int64(parts.count))]),
            details: parts.map { safe($0.rawValue) })
    }

    private func unavailable(_ proposal: PlanProposal) -> PlanBanner {
        let reasons = proposal.blockers.map { localizer.string("md.blocker.\($0.rawValue)") }
        let text: String
        if proposal.blockers.contains(.addIn) {
            text = localizer.string(UIKey.optimizeUnavailableAddIn.rawValue)
        } else if !proposal.blockers.isEmpty {
            text = localizer.string(UIKey.optimizeUnavailableAnalysisOnly.rawValue)
        } else if proposal.problem != nil {
            text = localizer.string(UIKey.optimizeUnavailableProblem.rawValue)
        } else if !proposal.failedModules.isEmpty {
            text = localizer.string(
                UIKey.optimizeUnavailableModuleFailed.rawValue,
                [.literal(proposal.failedModules.map { safe($0.rawValue) }.joined(separator: ", "))])
        } else {
            text = localizer.string(UIKey.optimizeUnavailableEmpty.rawValue)
        }
        return PlanBanner(kind: proposal.blockers.isEmpty ? .warning : .info, text: text, details: reasons)
    }

    private func notOffered(_ input: PlanInput, hidden: Set<OpportunityID>) -> [PlanNote] {
        var notes: [PlanNote] = []
        for opportunity in input.proposal.opportunities where hidden.contains(opportunity.id) {
            notes.append(
                PlanNote(
                    id: notes.count + 1,
                    text: localizer.string(
                        UIKey.optimizeNotOfferedNothingToGain.rawValue, [.literal(opportunityName(opportunity.id))]),
                    code: safe(opportunity.id.rawValue), objects: []))
        }
        for finding in input.proposal.findings where finding.code.rawValue == Self.nothingToGainCode {
            notes.append(note(finding, id: notes.count + 1))
        }
        return notes
    }

    private static let nothingToGainCode = "PKG-001.nothingToGain"

    /// The findings of the optimizers except those that already say "not offered". Two modules may stop for the same
    /// reason: it is said once.
    private func notDone(_ findings: [Finding]) -> [PlanNote] {
        var notes: [PlanNote] = []
        var seen: Set<Finding> = []
        for finding in findings where finding.code.rawValue != Self.nothingToGainCode && seen.insert(finding).inserted {
            notes.append(note(finding, id: notes.count + 1))
        }
        return notes
    }

    private func note(_ finding: Finding, id: Int) -> PlanNote {
        PlanNote(
            id: id, text: safe(localizer.text(finding.message, redaction: redaction)),
            code: safe(finding.code.rawValue), objects: finding.subjects.map(describe))
    }

    private func describe(_ subject: ObjectRef) -> String {
        switch subject {
        case .part(let part), .sheet(.part(let part)):
            safe(part.rawValue)
        case .sheet(.tabIndex(let index)):
            localizer.string("md.subject.tab", [.integer(Int64(index) + 1)])
        case .relationship(let source, let id):
            safe(localizer.string("md.subject.relationship", [.literal(id), .part(source)]))
        case .imageUsage(let source, let id):
            safe(localizer.string("md.subject.image", [.literal(id), .part(source)]))
        }
    }

    private func sourceLine(_ source: PlanSource) -> String {
        let unknown = localizer.string("md.unknown")
        return localizer.string(
            UIKey.optimizeSource.rawValue,
            [.literal(safe(source.name)), .literal(source.size.map(localizer.byteCount) ?? unknown)])
    }

    private func safe(_ text: String) -> String {
        TextSafety.line(text)
    }
}
