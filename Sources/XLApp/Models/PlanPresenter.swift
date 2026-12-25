import XLCore
import XLModules
import XLPackage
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
        // links that wait for names are not useless: they go with the names
        Set(separate.filter { $0.value.isMeasured && $0.value.bytes == 0 && $0.value.waiting == nil }.keys)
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
        // nothing to offer is no obstacle to saving a corrected workbook
        let writable =
            proposal.canWrite || input.repaired != nil && proposal.blockers.isEmpty && proposal.problem == nil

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
                        [.literal(moduleNames(proposal.failedModules))]),
                    details: codes(proposal.failedModules)))
        }

        let offered = proposal.opportunities.filter { !hidden.contains($0.id) }
        let names = offered.filter(Self.isNames)
        var cards = offered.filter { !Self.isNames($0) }
            .map { card($0, input: input, selection: selection, status: status, locked: isDamaged || isChecking) }
        if !names.isEmpty {
            cards.append(
                namesCard(names, input: input, selection: selection, status: status, locked: isDamaged || isChecking))
        }
        var separate = input.separate
        separate[NameCardID.card] = PlanSeparate(
            bytes: names.reduce(0) { $0 + (input.separate[$1.id]?.bytes ?? 0) }, isMeasured: false,
            isApproximate: false)
        // a figure that hangs on another tick: the place of the card does not
        let ids = Set(offered.map(\.id))
        for opportunity in offered where opportunity.heuristicAfter != nil {
            separate[opportunity.id] = PlanSeparate(
                bytes: opportunity.heuristic(with: ids)?.bytes ?? 0, isMeasured: false, isApproximate: false)
        }
        cards.sort(by: Self.ordered(separate: separate))
        // names and links stand side by side: the figure of the links changes with the names ticked, and the
        // cards are not to jump under the pointer for it
        let linked = Set(offered.filter { $0.changeSet.book?.part == .links }.map(\.id))
        if !names.isEmpty, let from = cards.firstIndex(where: { linked.contains($0.id) }) {
            let card = cards.remove(at: from)
            let after = cards.firstIndex { $0.id == NameCardID.card }.map { $0 + 1 } ?? cards.endIndex
            cards.insert(card, at: after)
        }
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
            notDone: notDone(
                (proposal.findings + reasons(input, selection: selection)).filter { !Self.isBookWarning($0) }),
            total: total,
            risk: risk,
            riskText: risk.flatMap {
                $0 == .low ? nil : localizer.string(UIKey.optimizeSelectionConsent.rawValue)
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
        let title = cardTitle(opportunity.id)
        let counts = OptimizationCounts.adjusted(
            input.counts[opportunity.id] ?? [], of: opportunity, among: input.proposal.opportunities, selection)
        let sized = cardFigure(opportunity, input: input, selected: selected, status: status)
        // a tidy operation is measured in things: they come first, the bytes under them
        // the plan alone says what goes, so the card has a number even when the analysis gave no "was N"
        let offered = input.proposal.opportunities
        let removed = OptimizationCounts.removed(
            by: opportunity, withUnused: OptimizationCounts.unusedIsSelected(offered, selection))
        let counted = opportunity.benefit == .tidy && !removed.isEmpty
        let figure = counted ? countFigure(removed, counts, ifSelected: !selected) : sized
        var detail = counted ? sizeChange(sized) : cells(opportunity)
        // what the links add depends on the names that go with them (design 4.2, 6)
        if opportunity.changeSet.book?.part == .links,
            input.proposal.opportunities.contains(where: { Self.isNames($0) && selection.contains($0.id) })
        {
            detail = localizer.string(UIKey.optimizeLinksWithNames.rawValue)
        }
        let sheets = input.proposal.printerSheetCount(for: [opportunity.id])
        var warnings = opportunity.confirmations.compactMap { confirmations.warning($0, sheets: sheets) }
        var notes: [String] = []
        if opportunity.changeSet.book?.part == .links {
            warnings += bookWarnings(input.proposal.findings, of: [opportunity.module])
            notes = linkNotes(opportunity, input: input, selected: selected, status: status)
        }
        if opportunity.changeSet.styles != nil {
            warnings += bookWarnings(input.proposal.findings, of: [opportunity.module])
            notes = styleNotes(input.proposal.examples[opportunity.id] ?? [], removed)
        }
        let state = localizer.string(
            (selected ? UIKey.optimizeCardSelected : UIKey.optimizeCardNotSelected).rawValue)
        let warning = warnings.isEmpty ? nil : warnings.joined(separator: " ")
        let consent = consentLabel(opportunity.risk)
        var spoken = PlanCard.spoken(title: title, consent: consent, figure: figure.spoken, localizer)
        if let detail { spoken += ". " + detail }
        let names = sheetNames(opportunity, input)
        let sheetLine = sheetLine(names)
        if let sheetLine { spoken += ". " + sheetLine }
        if let warning { spoken += ". " + warning }
        for note in notes { spoken += ". " + note }
        var card = PlanCard(
            id: opportunity.id, title: title, summary: summary(opportunity.id), risk: opportunity.risk,
            riskLabel: consent, isSelected: selected, isEnabled: !locked, figure: figure, detail: detail,
            counts: counts, warning: warning, sheets: sheetLine,
            allSheets: names.count > Self.namedSheets ? names : [],
            code: safe(opportunity.id.rawValue), spoken: spoken, spokenState: state)
        card.notes = notes
        card.hasList = opportunity.changeSet.book != nil
        return card
    }

    /// A few of the styles that go, by name, and what a great many of them cost in Excel.
    private func styleNotes(_ examples: [OperationExample], _ removed: [OptimizationCounts.Removed]) -> [String] {
        var notes: [String] = []
        if !examples.isEmpty {
            let names = examples.map { example in
                let name = safe(example.name)
                return quoted(name.count > Self.nameLength ? name.prefix(Self.nameLength) + "…" : name)
            }
            notes.append(
                localizer.string(
                    UIKey.optimizeStylesExamples.rawValue, [.literal(names.joined(separator: ", "))]))
        }
        if removed.contains(where: { $0.what == .styles && $0.number >= Int64(NamedStyleOptimizer.manyStyles) }) {
            notes.append(localizer.string(UIKey.optimizeStylesFaster.rawValue))
        }
        return notes
    }

    /// Excel allows 255 characters in the name of a style: five of them would fill the card.
    private static let nameLength = 40

    private func quoted(_ name: String) -> String {
        localizer.language == .ru ? "«\(name)»" : "“\(name)”"
    }

    // MARK: Names and links

    private static func isNames(_ opportunity: OptimizationOpportunity) -> Bool {
        if case .names = opportunity.changeSet.book?.part { true } else { false }
    }

    /// The one card of the four groups of names: its checkbox takes the ticked groups, its figure counts names.
    private func namesCard(
        _ opportunities: [OptimizationOpportunity], input: PlanInput, selection: Set<OpportunityID>,
        status: PlanEstimateStatus, locked: Bool
    ) -> PlanCard {
        let selected = opportunities.contains { selection.contains($0.id) }
        var found: [NameGroup: Int] = [:]
        for candidate in opportunities.first?.changeSet.book?.basis.candidates ?? [] {
            found[candidate.group, default: 0] += 1
        }
        let groups = opportunities.compactMap { opportunity -> (NameGroup, OptimizationOpportunity)? in
            guard case .names(let group) = opportunity.changeSet.book?.part else { return nil }
            return (group, opportunity)
        }
        .sorted { $0.0.rawValue < $1.0.rawValue }
        let ticked = groups.filter { input.nameTicks.contains($0.0) }
        let outcome = status == .exact && selected ? input.chosen?.book : nil
        let count =
            outcome.map { $0.removedNames.count } ?? ticked.reduce(0) { $0 + (found[$1.0] ?? 0) }
        let number = localizer.integer(Int64(count))
        let words = localizer.string(UIKey.optimizeNamesFigure.rawValue, [.literal(number)])
        let figure = PlanFigure(text: words, bytes: nil, isApproximate: false, isIfSelected: !selected, spoken: words)

        var bytes: Int64 = 0
        var approximate = false
        if selected, status == .exact, let chosen = input.chosen {
            let ids = Set(groups.map(\.1.id))
            bytes = chosen.savings.filter { ids.contains($0.id) }.reduce(0) { $0 + $1.bytes }
        } else {
            for (_, opportunity) in ticked {
                bytes += input.separate[opportunity.id]?.bytes ?? max(0, opportunity.heuristic?.bytes ?? 0)
            }
            approximate = true
        }
        let size = sizeChange(makeFigure(bytes, approximate: approximate, ifSelected: !selected))

        var notes: [String] = []
        let held = outcome?.groups.reduce(0) { $0 + $1.held } ?? 0
        if held > 0 {
            notes.append(
                localizer.string(UIKey.optimizeNamesHeld.rawValue, [.literal(localizer.integer(Int64(held)))]))
        }
        let confirmed = Set((ticked.isEmpty ? groups : ticked).flatMap(\.1.confirmations))
        let warnings =
            confirmed.sorted().compactMap { confirmations.warning($0, sheets: 0) }
            + bookWarnings(input.proposal.findings, of: [NameOptimizer.moduleID])
        let warning = warnings.isEmpty ? nil : warnings.joined(separator: " ")
        let title = localizer.string(UIKey.optimizeNamesTitle.rawValue)
        let risk = opportunities.map(\.risk).max() ?? .medium
        let consent = consentLabel(risk)
        let state = localizer.string(
            (selected ? UIKey.optimizeCardSelected : UIKey.optimizeCardNotSelected).rawValue)
        var spoken = PlanCard.spoken(title: title, consent: consent, figure: words, localizer)
        for line in [size, warning].compactMap(\.self) + notes { spoken += ". " + line }
        var card = PlanCard(
            id: NameCardID.card, title: title, summary: localizer.string(UIKey.optimizeOpName001Summary.rawValue),
            risk: risk, riskLabel: consent, isSelected: selected,
            isEnabled: !locked && !(ticked.isEmpty && !selected),
            figure: figure, detail: size, counts: [], warning: warning,
            code: safe(NameCardID.card.rawValue), spoken: spoken, spokenState: state)
        card.groups = groups.map { group, opportunity in
            PlanNameGroup(
                id: opportunity.id,
                title: localizer.string(
                    "ui.optimize.names.group.\(Self.key(group))",
                    [.literal(localizer.integer(Int64(found[group] ?? 0)))]),
                isTicked: input.nameTicks.contains(group))
        }
        card.groupsAnswer = !locked
        card.notes = notes
        card.hasList = true
        return card
    }

    private static func key(_ group: NameGroup) -> String {
        switch group {
        case .broken: "broken"
        case .external: "external"
        case .ordinary: "ordinary"
        case .hidden: "hidden"
        }
    }

    /// How many links go, and those that wait: with LINK-001 selected the dry run of the selection says, otherwise
    /// the one of the links alone.
    private func linkNotes(
        _ opportunity: OptimizationOpportunity, input: PlanInput, selected: Bool, status: PlanEstimateStatus
    ) -> [String] {
        var notes: [String] = []
        let exact = status == .exact && selected ? input.chosen : nil
        if let removed = exact?.book?.removedLinks.count, removed > 0 {
            notes.append(
                localizer.string(
                    UIKey.optimizeLinksRemoved.rawValue, [.literal(localizer.integer(Int64(removed)))]))
        }
        let waiting = exact == nil ? input.separate[opportunity.id]?.waiting : exact?.waiting
        if let waiting, waiting.count > 0 {
            notes.append(
                localizer.string(
                    UIKey.optimizeLinksWaiting.rawValue,
                    [.literal(localizer.integer(Int64(waiting.count))), .literal(localizer.byteCount(waiting.bytes))]))
        }
        return notes
    }

    /// The names of the warnings of the search for names, links and styles: macros, `INDIRECT`, Power Query. They stand
    /// on the cards and in the sheet of confirmations, not among what will not be done.
    static func isBookWarning(_ finding: Finding) -> Bool {
        let code = finding.code.rawValue
        guard ["NAME-001.", "LINK-001.", "STYLE-002.", "STYLE-003."].contains(where: code.hasPrefix) else {
            return false
        }
        return BookWarning.allCases.contains { code.hasSuffix(".\($0.rawValue)") }
    }

    static func isOf(_ finding: Finding, _ modules: some Sequence<ModuleID>) -> Bool {
        modules.contains { finding.code.rawValue.hasPrefix($0.rawValue + ".") }
    }

    private func bookWarnings(_ findings: [Finding], of modules: [ModuleID]) -> [String] {
        findings.filter { Self.isBookWarning($0) && Self.isOf($0, modules) }
            .map { safe(localizer.text($0.message, redaction: redaction)) }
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
        let shown = names.prefix(Self.namedSheets).map(quoted).joined(separator: ", ")
        let more = names.count - Self.namedSheets
        return more > 0
            ? localizer.string(
                UIKey.optimizeCardSheetsMore.rawValue, [.literal(shown), .literal(localizer.integer(Int64(more)))])
            : localizer.string(UIKey.optimizeCardSheets.rawValue, [.literal(shown)])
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
        if let guess = opportunity.heuristic(with: input.selection) {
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
            // the figure of its card is the saving
            case .styles, .mergedStyles: return localizer.integer(item.number)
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

    /// What a card is called: by what it does for the workbook. The result says the same; the reports
    /// keep `opportunityName`.
    func cardTitle(_ id: OpportunityID) -> String {
        let key: UIKey? =
            switch id.rawValue {
            case "PKG-001": .optimizeOpPkg001Title
            case "PKG-003": .optimizeOpPkg003Title
            case "META-001.thumbnail": .optimizeOpMeta001ThumbnailTitle
            case "META-001.printerSettings": .optimizeOpMeta001PrinterSettingsTitle
            case "RANGE-001": .optimizeOpRange001Title
            case "RANGE-001.noData": .optimizeOpRange001NoDataTitle
            case "RANGE-002": .optimizeOpRange002Title
            case "RANGE-003": .optimizeOpRange003Title
            case "LINK-001": .optimizeOpLink001Title
            case "STYLE-002": .optimizeOpStyle002Title
            case "STYLE-003": .optimizeOpStyle003Title
            default: nil
            }
        return key.map { localizer.string($0.rawValue) } ?? opportunityName(id)
    }

    /// What a module that failed would have offered, by the names of its cards; the code is in the details.
    private func moduleNames(_ modules: [ModuleID]) -> String {
        modules.flatMap { module -> [String] in
            switch module.rawValue {
            case "META-001": ["META-001.thumbnail", "META-001.printerSettings"].map(title)
            case "RANGE-001": ["RANGE-001", "RANGE-001.noData"].map(title)
            case NameCardID.card.rawValue: [localizer.string(UIKey.optimizeNamesTitle.rawValue)]
            default: [title(module.rawValue)]
            }
        }
        .map(quoted).joined(separator: ", ")
    }

    private func title(_ id: String) -> String { cardTitle(OpportunityID(rawValue: id)) }

    /// "Code: PKG-001"
    private func codes(_ modules: [ModuleID]) -> [String] {
        modules.map { localizer.string(UIKey.findingsCode.rawValue) + ": " + safe($0.rawValue) }
    }

    /// Empty for LOW: nothing is asked about it.
    private func consentLabel(_ risk: RiskLevel) -> String {
        risk == .low ? "" : localizer.string(UIKey.optimizeCardNeedsConsent.rawValue)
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
            case "LINK-001": .optimizeOpLink001Summary
            case "STYLE-002": .optimizeOpStyle002Summary
            case "STYLE-003": .optimizeOpStyle003Summary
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
        let asIs = selection.isEmpty ? input.repaired : nil
        guard !selection.isEmpty || asIs != nil else { return nil }
        let exact = status == .exact ? input.chosen : nil
        guard let sourceSize = input.repaired?.source ?? exact?.sourceSize ?? input.source.size else { return nil }
        let result: Int64
        if let asIs {
            result = asIs.corrected
        } else if let exact {
            result = exact.resultSize
        } else {
            let whole = input.repaired?.corrected ?? sourceSize
            result = whole - min(max(0, input.heuristic.bytes), whole)
        }
        let status = asIs == nil ? status : .exact
        let approximate = exact == nil && asIs == nil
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
        // what the repair itself added is service too
        let overhead = exact.map { $0.overhead + sourceSize - $0.sourceSize }.flatMap { $0 == 0 ? nil : $0 }.map {
            localizer.string(UIKey.optimizeTotalOverhead.rawValue, [.literal(localizer.byteCount($0))])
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
            // the note says the same sum and why it is not that of the cards
            selectedText: sharedNote == nil ? input.selected.map { line(.optimizeTotalSelected, $0) } : nil,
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
        if input.repaired != nil { return (true, nil) }  // as it is, whatever is selected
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
                [.literal(moduleNames(proposal.failedModules))])
        } else {
            text = localizer.string(UIKey.optimizeUnavailableEmpty.rawValue)
        }
        return PlanBanner(
            kind: proposal.blockers.isEmpty ? .warning : .info, text: text,
            details: reasons
                + (proposal.blockers.isEmpty && proposal.problem == nil ? codes(proposal.failedModules) : []))
    }

    private func notOffered(_ input: PlanInput, hidden: Set<OpportunityID>) -> [PlanNote] {
        var notes: [PlanNote] = []
        for opportunity in input.proposal.opportunities where hidden.contains(opportunity.id) {
            notes.append(
                PlanNote(
                    id: notes.count + 1,
                    text: localizer.string(
                        UIKey.optimizeNotOfferedNothingToGain.rawValue, [.literal(cardTitle(opportunity.id))]),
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
        case .cellRange(let key, let ref):
            safe(localizer.cellRange(key, ref))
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
