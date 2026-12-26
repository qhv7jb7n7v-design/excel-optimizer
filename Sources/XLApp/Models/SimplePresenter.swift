import Foundation
import XLCore
import XLModules
import XLReport

// The words and figures of the simple view (design 6.1, sections 3 to 5). Sizes come from `PlanTotal`, `PlanCard` and
// `ResultScreen`; only the percent of `found.less` is counted here. No SwiftUI.

/// What the step "Copy" is about: `OptimizationModel.Phase` without what the simple view does not need.
enum SimpleCopyState: Sendable {
    case writing(WriteProgress)
    /// `.saved` or `.nothingToOptimize`.
    case result(ResultScreen)
    case failed(OptimizeFailure, retry: SimpleRetry?)
}

/// What the frame depends on.
struct SimpleChromeInput: Sendable {
    var step: SimpleStep
    var finding: SimpleFinding
    var plan: SimplePlan?
    var screen: PlanScreen?
    var fileName: String
    /// Only for the step "Copy".
    var copy: SimpleCopyState?
    /// Of the model: the write was cancelled, a file came during a write.
    var notice: OptimizeNotice?
    /// Excel did not open the copy.
    var excelFailure: ExcelOpener.Failure?
    var isExcelInstalled = true
    /// The workbook is of Google Sheets, and "Adapt for Excel" may be pressed.
    var canAdapt = false

    /// Nothing else can be done with the workbook on this step.
    var isOnlyAdaptation: Bool {
        canAdapt && step == .found && finding != .loading && finding != .optimizable
    }
}

struct SimplePresenter: Sendable {
    private let localizer: Localizer
    private let titles: PlanPresenter
    private let confirmations: ConfirmationPresenter
    private let failures: ExecutionFailurePresenter
    private let results: ResultPresenter
    private let mode: ContentMode

    init(language: ReportLanguage, mode: ContentMode = .repair) {
        self.mode = mode
        localizer = Localizer(language: language)
        titles = PlanPresenter(language: language)
        confirmations = ConfirmationPresenter(language: language)
        failures = ExecutionFailurePresenter(language: language, mode: mode)
        results = ResultPresenter(language: language)
    }

    // MARK: What was found

    /// `unavailable` is that of the phase `.unavailable`; `screen` and `plan` are nil while the plan is being made.
    func finding(
        policy: FormatPolicy, unavailable: OptimizeUnavailable?, screen: PlanScreen?, plan: SimplePlan?,
        threshold: SimpleQuestions.Threshold = .standard
    ) -> SimpleFinding {
        if let refusal = Self.refusal(policy) { return .refused(refusal) }
        switch unavailable {
        case .blocked(let blockers): return .refused(Self.refusal(blockers) ?? .analysisOnly)
        // the words of its banner are about operations
        case .planProblem: return .noPlan(string(.optimizeFailureInternal))
        case .nothingOffered(let failed) where failed.isEmpty: return .compact
        case .nothingOffered:
            if case .unavailable(let banner) = screen?.availability { return .noPlan(banner.text) }
            return .noPlan(string(.optimizeFailureInternal))
        case nil: break
        }
        guard let screen, let plan else { return .loading }
        // the only error over a plan is a damaged original
        if screen.banners.contains(where: { $0.kind == .error }) { return .refused(.corrupted) }
        let failed = screen.banners.first { $0.kind == .warning }
        if hasNothingToTake(screen, plan) {
            // a module that failed might have found something: not "already compact"
            return failed.map { .noPlan($0.text) } ?? .compact
        }
        return failed == nil && hasAlmostNothingToTake(screen, plan, threshold) ? .compact : .optimizable
    }

    /// All that is taken without asking is still selected, and the exact figure is too small to make a copy for. While
    /// the figure is rough the screen stays as it is, so that it does not change there and back.
    private func hasAlmostNothingToTake(
        _ screen: PlanScreen, _ plan: SimplePlan, _ threshold: SimpleQuestions.Threshold
    ) -> Bool {
        guard plan.questions.allSatisfy({ $0.kind == .signature }), !plan.savesFaster, !screen.isLocked,
            let total = screen.total, total.status == .exact,
            screen.cards.allSatisfy({ $0.isSelected || !plan.automatic.contains($0.id) })
        else { return false }
        return !threshold.isWorthCopying(saved: total.savedBytes, sourceSize: total.sourceSize)
    }

    /// Nothing is offered to the simple view, or the exact figure says that a copy gains nothing. The signature is
    /// a consent, not something to remove.
    private func hasNothingToTake(_ screen: PlanScreen, _ plan: SimplePlan) -> Bool {
        guard plan.questions.allSatisfy({ $0.kind == .signature }) else { return false }
        if plan.automatic.isDisjoint(with: screen.cards.map(\.id)) { return true }
        return screen.total?.status == .exact && !screen.isLocked && !screen.canSave
    }

    private static func refusal(_ policy: FormatPolicy) -> SimpleRefusal? {
        switch policy.displayVerdict {
        case .legacyXls: .legacyXls
        case .encrypted: .encrypted
        case .notSpreadsheet: .notSpreadsheet
        case .corrupted: .corrupted
        case .unsupported: .unsupported
        case .analysisOnly: refusal(policy.writeBlockers) ?? .analysisOnly
        case .supported, .packageOnly: nil
        }
    }

    /// The extension comes before the damage: with a wrong one Excel does not open the file to repair it.
    private static func refusal(_ blockers: [WriteBlocker]) -> SimpleRefusal? {
        if blockers.isEmpty { return nil }
        if blockers.contains(.addIn) { return .addIn }
        if blockers.contains(.extensionMismatch) { return .wrongExtension }
        return blockers.contains(.crcMismatchInSource) ? .corrupted : .analysisOnly
    }

    /// Macros of the workbook: a project of VBA, as the map of its weight has it, or sheets of Excel 4 macros, listed
    /// in the workbook or only lying in the file.
    static func hasMacros(_ report: ReportScreen) -> Bool {
        let map = report.weightMap?.content
        return map?.categories.contains { $0.id == .vba } == true
            || map?.parts.contains { $0.id.lowercased().contains("/macrosheets/") } == true
            || (report.findingGroups + report.noteGroups).contains { group in
                group.rows.contains { $0.code == "A-02.macroSheetsPresent" }
            }
    }

    // MARK: Step 2

    /// That Excel may not open the workbook comes before everything about its size, whatever was found.
    func found(
        _ finding: SimpleFinding, plan: SimplePlan?, screen: PlanScreen?, report: ReportScreen, hasMacros: Bool
    ) -> SimpleFoundScreen {
        var found = ofSize(finding, plan: plan, screen: screen, report: report, hasMacros: hasMacros)
        guard report.mayNotOpen else { return found }
        let outcome: String? =
            switch finding {
            case .compact, .optimizable: outcome(plan)
            case .loading, .refused, .noPlan: nil
            }
        found.opening = opening(report, outcome: outcome)
        found.sizeTitle = found.title
        found.title = string(.simpleFoundMayNotOpenTitle)
        return found
    }

    /// "Up to 30 MB more can be removed in the advanced view." nil: not as much as would be worth a question.
    func moreInAdvanced(_ plan: SimplePlan) -> String? {
        plan.hasMoreInAdvanced ? string(.simplePermMoreAdvanced, amount(plan.advancedOnlyBytes)) : nil
    }

    private func ofSize(
        _ finding: SimpleFinding, plan: SimplePlan?, screen: PlanScreen?, report: ReportScreen, hasMacros: Bool
    ) -> SimpleFoundScreen {
        let problems = problems(report)
        switch finding {
        case .loading:
            return SimpleFoundScreen(title: string(.optimizeLoading), lines: [])
        case .refused(let refusal):
            return SimpleFoundScreen(
                title: string(.simpleRefusedTitle),
                lines: [SimpleLine(text: string(Self.key(refusal)))], details: problems)
        case .noPlan(let words):
            return SimpleFoundScreen(
                title: string(.simpleNoPlanTitle), lines: [SimpleLine(text: words)], details: problems)
        case .compact:
            if let more = plan.flatMap(moreInAdvanced) {
                return SimpleFoundScreen(
                    title: string(.simpleCompactAdvancedTitle), lines: [SimpleLine(text: more)], details: problems)
            }
            // "nothing was found" is not true when a copy would gain a little or the advanced view has something
            let isLeft =
                screen?.canSave == true
                || plan.map { !$0.advancedOnly.isEmpty || $0.advancedOnlyBytes > 0 } == true
            return SimpleFoundScreen(
                title: string(.simpleCompactTitle),
                lines: [SimpleLine(text: string(isLeft ? .simpleCompactAlmost : .simpleCompactText))],
                details: problems + [plan.flatMap(rest)].compactMap(\.self), isCompact: true)
        case .optimizable:
            break
        }
        let taken = screen?.cards.filter { $0.isSelected && plan?.automatic.contains($0.id) == true } ?? []
        var lines: [SimpleLine] = []
        if let will = will(taken) { lines.append(SimpleLine(text: will)) }
        lines.append(SimpleLine(text: string(.simpleFoundKeep)))
        if hasMacros { lines.append(SimpleLine(text: string(.simpleFoundMacros))) }
        // a module failed and the others have their plan: on the screen if there is room, else under "Details"
        var failed: [SimpleDisclosure] = []
        if let banner = screen?.banners.first(where: { $0.kind == .warning }) {
            if lines.count < SimpleFoundScreen.lineLimit {
                lines.append(SimpleLine(kind: .warning, text: banner.text))
            } else {
                failed = [SimpleDisclosure(title: string(.simpleMore), items: [SimpleItem(id: 0, title: banner.text)])]
            }
        } else if let plan, plan.questions.isEmpty {
            // not after a failure: what that module would ask about is not known
            lines.append(SimpleLine(text: nothingToAsk(plan)))
        }
        return SimpleFoundScreen(
            title: string(.simpleFoundTitle), sizes: screen?.total.map(sizes), lines: lines,
            details: whatExactly(taken) + problems + failed)
    }

    /// Why there is no step "Permissions": without the words it looks lost.
    private func nothingToAsk(_ plan: SimplePlan) -> String {
        if plan.hasMoreInAdvanced { return string(.simpleFoundNoQuestionsMore, amount(plan.advancedOnlyBytes)) }
        return string(plan.advancedOnly.isEmpty ? .simpleFoundNoQuestions : .simpleFoundNoQuestionsLittle)
    }

    /// Whether the next step does anything about it, as `SimpleQuestions` has proved; else the words of the notice.
    private func outcome(_ plan: SimplePlan?) -> String {
        let questions = plan?.questions ?? []
        if questions.contains(where: \.fixesOpening) { return string(.simpleFoundMayNotOpenFixable) }
        if questions.contains(where: \.mightFixOpening) { return string(.simpleFoundMayNotOpenMaybe) }
        return localizer.string("problem.opening.note")
    }

    /// First one reason of each kind, then the same on other sheets. The advice stands once under those it is for.
    private func opening(_ report: ReportScreen, outcome: String?) -> SimpleOpening {
        let rows = report.problems.filter { $0.topic == .opening }.flatMap(\.rows)
        let first = rows.map { (text: $0.wordings.first ?? $0.finding.message, advice: $0.advice?.value) }
        let other = rows.flatMap { row in row.wordings.dropFirst().map { (text: $0, advice: row.advice?.value) } }
        let all = first + other
        func items(_ range: Range<Int>) -> [SimpleItem] {
            range.map { index in
                let isRepeated = index + 1 < range.upperBound && all[index + 1].advice == all[index].advice
                return SimpleItem(id: index, title: all[index].text, text: isRepeated ? nil : all[index].advice)
            }
        }
        let shown = min(SimpleOpening.reasonLimit, all.count)
        // the last line of a long list is "and more: 5"
        let hidden = all.count - shown + rows.reduce(0) { $0 + ($1.unlisted > 0 ? $1.unlisted - 1 : 0) }
        return SimpleOpening(
            reasons: items(0..<shown),
            more: shown == all.count
                ? nil
                : SimpleDisclosure(
                    title: string(.simpleFoundMayNotOpenMore, .integer(Int64(hidden))), items: items(shown..<all.count)),
            outcome: outcome)
    }

    /// "We remove what is not needed: …": the parts by their gain. The service data are always last: their words end
    /// with a clause.
    private func will(_ cards: [PlanCard]) -> String? {
        func bytes(_ ids: String...) -> Int64? {
            let found = cards.filter { ids.contains($0.id.rawValue) }
            return found.isEmpty ? nil : found.reduce(0) { $0 + ($1.figure.bytes ?? 0) }
        }
        let cleaned: [(key: UIKey, bytes: Int64?)] = [
            (.simplePartCells, bytes("RANGE-001")), (.simplePartStyles, bytes("STYLE-003")),
        ]
        var parts = cleaned.compactMap { part in part.bytes.map { (key: part.key, bytes: $0) } }
            .sorted { $0.bytes > $1.bytes }.map { string($0.key) }
        // the preview alone is not named: Excel does not always create it again
        if bytes("PKG-003") != nil { parts.append(string(.simplePartService)) }
        if !parts.isEmpty { return string(.simpleFoundWillLead, .literal(parts.joined(separator: ", "))) }
        return bytes("PKG-001") == nil ? nil : string(.simpleFoundWillPackOnly)
    }

    private func whatExactly(_ cards: [PlanCard]) -> [SimpleDisclosure] {
        guard !cards.isEmpty else { return [] }
        return [
            SimpleDisclosure(
                title: string(.simpleFoundWhatExactly),
                items: cards.enumerated().map { index, card in
                    SimpleItem(
                        id: index, title: card.title, text: card.summary.map(Self.firstSentence),
                        figure: (card.figure.bytes ?? 0) == 0 ? nil : card.figure.text)
                })
        ]
    }

    private func problems(_ report: ReportScreen) -> [SimpleDisclosure] {
        // why it may not open stands above, open
        let rows = report.problems.filter { $0.topic != .opening }.flatMap(\.rows)
        guard !rows.isEmpty else { return [] }
        return [
            SimpleDisclosure(
                title: string(.simpleFoundWhatWrong, .integer(Int64(rows.count))),
                items: rows.enumerated().map { index, row in
                    SimpleItem(id: index, title: row.finding.message, text: row.advice?.value)
                })
        ]
    }

    private static func firstSentence(_ text: String) -> String {
        guard let end = text.range(of: ". ") else { return text }
        return String(text[..<end.lowerBound]) + "."
    }

    private static func key(_ refusal: SimpleRefusal) -> UIKey {
        switch refusal {
        case .legacyXls: .simpleRefusedLegacyXls
        case .encrypted: .simpleRefusedEncrypted
        case .corrupted: .simpleRefusedCorrupted
        case .analysisOnly: .simpleRefusedAnalysisOnly
        case .wrongExtension: .simpleRefusedWrongExtension
        case .addIn: .simpleRefusedAddIn
        case .notSpreadsheet: .simpleRefusedNotSpreadsheet
        case .unsupported: .simpleRefusedUnsupported
        }
    }

    // MARK: Step 3

    /// `selection` is that of the model; the tick at the signature has no operation behind it. `hasMacros` adds what
    /// a macro may lose to the questions about names and rules.
    func permissions(
        _ plan: SimplePlan, selection: Set<OpportunityID>, isSignatureTicked: Bool, showsSignatureHint: Bool,
        screen: PlanScreen?, hasMacros: Bool
    ) -> SimplePermissionsScreen {
        let useless = useless(screen)
        func rows(_ questions: [SimpleQuestion]) -> [SimpleQuestionRow] {
            questions.map { question in
                if question.isUseless(useless) { return uselessRow(question) }
                let isOn =
                    question.kind == .signature
                    ? isSignatureTicked : !selection.isDisjoint(with: question.opportunities)
                return row(question.shown(for: selection), isOn: isOn, screen: screen, hasMacros: hasMacros)
            }
        }
        let advanced = plan.questions.filter { $0.kind == .fromAdvanced }
        let signatureOnly = plan.questions.allSatisfy { $0.kind == .signature }
        let hint: UIKey = plan.questions.contains(where: \.isRequired) ? .simplePermHintRequired : .simplePermHint
        return SimplePermissionsScreen(
            title: string(signatureOnly ? .simplePermTitleSigned : .simplePermTitle),
            hint: signatureOnly ? nil : string(hint),
            questions: rows(plan.questions.filter { $0.kind != .fromAdvanced }),
            advancedTitle: advanced.isEmpty ? nil : string(.simplePermFromAdvanced), advanced: rows(advanced),
            signatureHint: showsSignatureHint ? string(.simpleQSignedHint) : nil, rest: rest(plan))
    }

    /// The questions do not move while they are on the screen, and the model selects none of these any more.
    private func useless(_ screen: PlanScreen?) -> Set<String> { Set(screen?.notOffered.map(\.code) ?? []) }

    private func uselessRow(_ question: SimpleQuestion) -> SimpleQuestionRow {
        let title = title(question)
        let text = string(.simpleQUseless)
        return SimpleQuestionRow(
            id: question.id, title: title, text: text, isOn: false, isRequired: false, isEnabled: false,
            spoken: title + ". " + text)
    }

    private func row(
        _ question: SimpleQuestion, isOn: Bool, screen: PlanScreen?, hasMacros: Bool
    ) -> SimpleQuestionRow {
        let title = title(question)
        let text = consequence(question, screen: screen, hasMacros: hasMacros)
        let saved = question.savedBytes.flatMap { $0 > 0 ? localizer.byteCount($0) : nil }
        var spoken = title + ". " + text
        if let saved { spoken += " " + string(.optimizeFigureSpokenSaves, .literal(saved)) }
        return SimpleQuestionRow(
            id: question.id, title: title, text: text, figure: saved.map { "\u{2212}" + $0 }, isOn: isOn,
            isRequired: question.isRequired, spoken: spoken)
    }

    private func title(_ question: SimpleQuestion) -> String {
        let count = TextArgument.integer(Int64(question.count))
        switch question.kind {
        case .signature: return string(.simpleQSignedTitle)
        case .names where question.count == 0 && question.links == 0:
            return string(.optimizeConfirmDefinedNameRemovalTitle)
        case .names where question.count == 0: return string(.optimizeOpLink001Title)
        case .names where question.links == 0: return string(.simpleQNamesTitle, count)
        case .names: return string(.simpleQNamesTitleWithLinks, count, .integer(Int64(question.links)))
        case .plainNames: return string(.simpleQPlainNamesTitle, count)
        case .futureFormat: return string(.simpleQFormatTitle)
        case .blankSheets: return string(.optimizeOpRange001NoDataTitle)
        case .rules: return string(.optimizeOpRange003Title)
        case .styleMerge: return string(.optimizeOpStyle002Title)
        case .printer: return string(.simpleQPrinterTitle, count)
        case .macros: return string(.simpleQMacrosTitle)
        case .fromAdvanced: return question.opportunities.min().map(titles.cardTitle) ?? ""
        }
    }

    /// Everything the tick consents to: a confirmation without words of its own in the question gets those of the card.
    func consequence(_ question: SimpleQuestion, screen: PlanScreen?, hasMacros: Bool) -> String {
        var words: [String] = []
        var said: Set<WriteConfirmation> = []
        func say(_ key: UIKey, _ covered: WriteConfirmation...) {
            words.append(string(key))
            said.formUnion(covered)
        }
        switch question.kind {
        case .signature: say(.simpleQSignedText, .signedPackage)
        case .names:
            // first: "this" is the title, not the loss named after it
            if question.fixesOpening { say(.simpleQNamesFixes) }
            if question.grants.contains(.definedNameRemoval) { say(.simpleQNamesText, .definedNameRemoval) }
        case .plainNames:
            say(.simpleQPlainNamesText, .definedNameRemoval, .plainNameRemoval)
            if question.links > 0 {
                words.append(string(.simpleQPlainNamesLinks, .integer(Int64(question.links))))
            }
        case .futureFormat:
            say(.simpleQFormatText, .futureInputFormat)
            if question.grants.contains(.usedRangeChange) { say(.simpleQFormatMacros, .usedRangeChange) }
        case .blankSheets:
            say(.simpleQBlankText, .blankSheetFormats)
            if question.grants.contains(.usedRangeChange) { say(.simpleQFormatMacros, .usedRangeChange) }
        case .styleMerge:
            say(.simpleQMergeText, .namedStyleMerge)
            if question.grants.contains(.macrosMayUseStyleNames) {
                say(.simpleQMergeMacros, .macrosMayUseStyleNames)
            }
            if question.grants.contains(.usedRangeChange) { say(.simpleQFormatMacros, .usedRangeChange) }
        case .rules:
            say(.simpleQRulesText, .conditionalFormatMerge)
            if hasMacros { say(.simpleQRulesMacros) }
        case .printer: say(.simpleQPrinterText, .printerSettingsReset)
        case .macros:
            if question.grants.contains(.usedRangeChange) { say(.simpleQMacrosCells, .usedRangeChange) }
            if question.grants.contains(.macrosMayUseStyleNames) {
                say(.simpleQMacrosStyles, .macrosMayUseStyleNames)
            }
            say(.simpleQMacrosText)
        case .fromAdvanced: break
        }
        // the warning of a card has all the confirmations of its operation, the number of the sheets and what the
        // search for names could not see
        if question.kind == .fromAdvanced, let id = question.opportunities.first,
            let warning = screen?.cards.first(where: { $0.id == id })?.warning
        {
            return warning
        }
        if question.savesFaster { words.insert(string(.simpleQFaster), at: 0) }
        words += question.grants.subtracting(said).sorted().compactMap { grant in
            grant == .signedPackage
                ? string(.simpleQSignedText) : confirmations.warning(grant, sheets: question.count)
        }
        return (words + unseen(question, hasMacros: hasMacros).map { string($0) }).joined(separator: " ")
    }

    /// What the modules could not look through, in the words of the user. That a macro may name a removed style is in
    /// the text of its question already.
    private func unseen(_ question: SimpleQuestion, hasMacros: Bool) -> [UIKey] {
        func warns(_ warning: BookWarning, _ module: ModuleID) -> Bool {
            question.warnings.contains("\(module.rawValue).\(warning.rawValue)")
        }
        let isUnread = question.warnings.contains { $0.hasSuffix(".\(BookWarning.vbaUnreadable.rawValue)") }
        let (names, links) = (NameOptimizer.moduleID, LinkOptimizer.moduleID)
        var words: [UIKey] = []
        if isUnread {
            words.append(.simpleQMacrosUnread)
        } else {
            if question.grants.contains(.definedNameRemoval), hasMacros || warns(.vba, names) {
                words.append(.simpleQNamesMacros)
            }
            if question.grants.contains(.externalLinkRemoval), hasMacros || warns(.vba, links) {
                words.append(.simpleQLinksMacros)
            }
        }
        if warns(.indirect, names) { words.append(.simpleQNamesFormulas) }
        if warns(.powerQuery, names) || warns(.powerQuery, links) { words.append(.simpleQNamesQueries) }
        if warns(.activeXBinary, names) || warns(.activeXBinary, links) { words.append(.simpleQNamesControls) }
        return words
    }

    private func amount(_ bytes: Int64) -> TextArgument { .literal(localizer.byteCount(bytes)) }

    private func rest(_ plan: SimplePlan) -> SimpleDisclosure? {
        guard plan.advancedOnlyBytes > 0 else { return nil }
        return SimpleDisclosure(
            title: string(.simpleMore),
            items: [SimpleItem(id: 0, title: string(.simplePermMoreAdvanced, amount(plan.advancedOnlyBytes)))])
    }

    // MARK: Step 4

    /// nil: the phase has nothing for the step "Copy". `screen` is that of the plan the copy was made from.
    func copyState(
        _ phase: OptimizationModel.Phase, screen: PlanScreen?, retry: SimpleRetry?
    ) -> SimpleCopyState? {
        switch phase {
        case .writing(let progress): .writing(progress)
        case .result(let report): .result(results.screen(report, outcome: .saved, plan: screen))
        case .nothingToOptimize(let report):
            .result(results.screen(report, outcome: .nothingToOptimize, plan: screen))
        case .failed(let failure): .failed(failure, retry: retry)
        case .loading, .unavailable, .plan, .confirming, .choosingTarget: nil
        }
    }

    /// `plan` names an operation as its question did.
    func copy(
        _ state: SimpleCopyState, plan: SimplePlan?, cleanup: Cleanup? = nil, hasMacros: Bool
    ) -> SimpleCopyScreen {
        switch state {
        case .writing(let progress): .writing(writing(progress))
        case .result(let result) where result.outcome == .saved:
            .saved(saved(result, cleanup: cleanup, hasMacros: hasMacros))
        case .result:
            // the words of the result screen are about operations
            .stopped(
                SimpleStopped(
                    title: string(.optimizeResultTitleNothing), reason: string(.optimizeFailureNothing),
                    assurance: string(.simpleCopyFailedSafe)))
        case .failed(let failure, let retry): .stopped(stopped(failure, retry: retry, plan: plan))
        }
    }

    private func writing(_ progress: WriteProgress) -> SimpleWriting {
        let stage: SimpleWriting.Stage =
            switch progress.phase {
            case .verifyingSource, .writing: .writing
            case .validating, .committing: .comparing
            }
        return SimpleWriting(
            stage: stage, title: string(stage == .writing ? .simpleCopyWriting : .simpleCopyComparing),
            note: string(.simpleCopyReadOnly),
            fraction: progress.total > 0 ? min(1, max(0, Double(progress.done) / Double(progress.total))) : nil)
    }

    /// What went, counted in things.
    func cleaned(_ cleanup: Cleanup) -> SimpleCleanup {
        let rows = cleanup.items.map { item in
            func number(_ value: Int64) -> String {
                item.kind == .calcChain && value > 0 ? localizer.byteCount(value) : localizer.integer(value)
            }
            let title = string(Self.key(item.kind))
            let gone = number(item.removed)
            guard let before = item.before else {
                return SimpleCleanup.Row(
                    title: title, change: nil, removed: "(\u{2212}\(gone))",
                    spoken: string(.simpleCleanedSpokenRemoved, .literal(title), .literal(gone)))
            }
            let (was, now) = (number(before), number(before - item.removed))
            return SimpleCleanup.Row(
                title: title, change: "\(was) \u{2192} \(now)", removed: "(\u{2212}\(gone))",
                spoken: string(
                    .simpleCleanedSpoken, .literal(title), .literal(was), .literal(now), .literal(gone)))
        }
        let note: String? =
            if rows.isEmpty {
                string(.simpleCleanedNothing)
            } else {
                cleanup.packed > 0 ? string(.simpleCleanedPacked, amount(cleanup.packed)) : nil
            }
        return SimpleCleanup(title: rows.isEmpty ? nil : string(.simpleCleanedTitle), rows: rows, note: note)
    }

    private static func key(_ kind: Cleanup.Kind) -> UIKey {
        switch kind {
        case .cells: .simpleCleanedCells
        case .styles: .simpleCleanedStyles
        case .names: .simpleCleanedNames
        case .links: .simpleCleanedLinks
        case .rules: .simpleCleanedRules
        case .rows: .simpleCleanedRows
        case .columns: .simpleCleanedColumns
        case .printer: .simpleCleanedPrinter
        case .thumbnail: .simpleCleanedThumbnail
        case .calcChain: .simpleCleanedCalcChain
        }
    }

    private func saved(_ result: ResultScreen, cleanup: Cleanup?, hasMacros: Bool) -> SimpleSaved {
        let fileName = TextSafety.line(result.fileName ?? "")
        let semantics = result.semantics.split(separator: "\n").map(String.init)
        var lines: [SimpleLine] =
            switch result.semanticsPassed {
            case true?: [SimpleLine(kind: .passed, text: string(.simpleCopyDoneValues))]
            case nil: semantics.map { SimpleLine(kind: .passed, text: $0) }
            case false?: semantics.map { SimpleLine(kind: .warning, text: $0) }
            }
        if result.verificationPassed {
            lines.append(SimpleLine(kind: .passed, text: string(.simpleCopyDoneSource)))
        }
        if let words = result.notExcel { lines.append(SimpleLine(text: words)) }
        if hasMacros { lines.append(SimpleLine(text: string(.simpleCopyDoneMacros))) }
        if ExcelOpener.isTemplate(URL(filePath: fileName)) {
            lines.append(SimpleLine(text: string(.optimizeResultExcelTemplate)))
        }

        var items = result.rows.filter { !$0.isService }.map { row in
            (title: row.name, text: row.detail, figure: row.bytes == 0 ? nil : row.text)
        }
        // without a comparison of the sheets its words are on the screen already
        let checks = [result.verification] + (result.semanticsPassed == nil ? [] : semantics)
        items += checks.map { (title: $0, text: nil, figure: nil) }
        return SimpleSaved(
            title: result.headline, fileName: fileName, sizes: sizes(result), lines: lines,
            cleanup: cleanup.map(cleaned),
            details: SimpleDisclosure(
                title: string(.simpleCopyDoneMore),
                items: items.enumerated().map { index, item in
                    SimpleItem(id: index, title: item.title, text: item.text, figure: item.figure)
                }))
    }

    private func stopped(_ failure: OptimizeFailure, retry: SimpleRetry?, plan: SimplePlan?) -> SimpleStopped {
        let shown = failures.presentation(failure)
        var details = Self.isInternal(failure) ? [] : shown.details
        if Self.isDamagedCopy(failure, shown) { details.insert(string(.simpleCopyFailedReport), at: 0) }
        return SimpleStopped(
            title: string(.simpleCopyFailedTitle), reason: reason(failure, shown, retry: retry, plan: plan),
            assurance: assurance(failure, shown, retry: retry),
            details: details.isEmpty
                ? nil
                : SimpleDisclosure(
                    title: string(.simpleMore),
                    items: details.enumerated().map { SimpleItem(id: $0.offset, title: $0.element) }))
    }

    private func reason(
        _ failure: OptimizeFailure, _ shown: ExecutionFailurePresentation, retry: SimpleRetry?, plan: SimplePlan?
    ) -> String {
        if case .without(let id)? = retry {
            // a question of several operations would name more than the button leaves out
            let asked = plan?.questions.first { $0.opportunities == [id] }.map(title)
            return string(.simpleCopyFailedAfter, .literal(asked ?? titles.cardTitle(id)))
        }
        if Self.isDamagedCopy(failure, shown) { return string(.simpleCopyFailedCheck) }
        guard case .execution(let error) = failure else { return shown.body }
        switch error {
        // their own words speak of operations and of the plan of the advanced view
        case .semanticsChanged: return string(.simpleCopyFailedDifference)
        case .confirmationMissing: return string(.optimizeConfirmSheetTitle)
        case .blocked(let blockers): return Self.refusal(blockers).map { string(Self.key($0)) } ?? shown.body
        default: return shown.body
        }
    }

    private func assurance(
        _ failure: OptimizeFailure, _ shown: ExecutionFailurePresentation, retry: SimpleRetry?
    ) -> String? {
        if shown.action == .reopenSource { return nil }
        let safe: UIKey =
            switch failure {
            // "intact" next to "the file is damaged" would be a contradiction
            case .execution(.sourcePartUnreadable), .execution(.blocked): .optimizeFailureAssuranceSourceUnchanged
            default: .simpleCopyFailedSafe
            }
        switch retry {
        case .without?: return string(safe) + " " + string(.simpleCopyFailedRest)
        case .packOnly?: return string(safe) + " " + string(.simpleCopyFailedPackOnlyNote)
        case nil: return string(safe)
        }
    }

    /// The check of the file itself (L1) failed, and not because the original changed.
    private static func isDamagedCopy(_ failure: OptimizeFailure, _ shown: ExecutionFailurePresentation) -> Bool {
        guard case .execution(.validationFailed) = failure else { return false }
        return shown.action != .reopenSource
    }

    /// The details of a program error are the values of its types, with the codes of the operations.
    private static func isInternal(_ failure: OptimizeFailure) -> Bool {
        guard case .execution(let error) = failure else { return false }
        switch error {
        case .plan, .unwritable, .sourceNotWritable, .partNotInSource, .rewriteLengthChanged, .rewriteFailed,
            .auditFailed:
            return true
        default: return false
        }
    }

    // MARK: Frame

    func chrome(_ input: SimpleChromeInput) -> SimpleChromeModel {
        // a compact workbook with a signature: there is nothing to consent to
        let asks =
            input.step == .permissions || input.finding != .compact && input.plan?.needsPermissions == true
        let steps = SimpleStep.allCases.filter { $0 != .permissions || asks }
        let row = buttons(input)
        let position = (steps.firstIndex(of: input.step) ?? 0) + 1
        var isDone = false
        if input.step == .copy, case .result(let result)? = input.copy { isDone = result.outcome == .saved }
        return SimpleChromeModel(
            steps: steps, current: input.step, isDone: isDone,
            spokenStep: string(
                .simpleStepSpoken, .integer(Int64(position)), .integer(Int64(steps.count)),
                .literal(string(input.step.title))),
            safeLine: safeLine(input),
            // why the button is off comes before the news
            notice: row.blocked ?? news(input), primary: row.primary, back: row.back, extra: row.extra)
    }

    private struct Buttons {
        var primary: SimpleButton?
        var back: SimpleButton?
        var extra: [SimpleButton] = []
        /// Why `primary` is off.
        var blocked: String?
    }

    private func buttons(_ input: SimpleChromeInput) -> Buttons {
        let back = button(.simpleBack, .back)
        let another = button(.simpleAnother, .anotherBook)
        if input.step == .copy { return copyButtons(input, back: back, another: another) }
        switch input.finding {
        case .loading: return Buttons(back: back)
        case .refused, .noPlan, .compact:
            return input.isOnlyAdaptation
                ? Buttons(primary: button(.googleStart, .adapt), back: another) : Buttons(primary: another)
        case .optimizable: break
        }
        var row = Buttons(back: back)
        if input.screen?.isLocked == true {
            row.blocked = string(.optimizeHintChecking)
        }
        let asksNext = input.step != .permissions && input.plan?.needsPermissions == true
        // everything is turned off in the advanced view, and here there is nothing to tick
        let useless = useless(input.screen)
        let isStuck = input.plan?.questions.allSatisfy { $0.kind == .signature } != false
        let isInVain =
            !isStuck
            && input.plan?.questions.allSatisfy { $0.kind == .signature || $0.isUseless(useless) } == true
        if row.blocked == nil, input.screen?.canSave != true, isStuck || !asksNext {
            row.blocked = string(
                isStuck ? .simpleFoundNothingSelected : isInVain ? .simplePermNothingLeft : .simplePermNothingYet)
        }
        row.primary = button(
            asksNext ? .simpleNext : .simpleSave, asksNext ? .next : .save, isEnabled: row.blocked == nil)
        return row
    }

    private func copyButtons(_ input: SimpleChromeInput, back: SimpleButton, another: SimpleButton) -> Buttons {
        switch input.copy {
        case nil: return Buttons()
        case .writing(let progress)?:
            return Buttons(
                back: button(.optimizeProgressCancel, .cancelWrite, isEnabled: progress.phase != .committing))
        case .result(let result)? where result.outcome == .saved:
            let finder = button(.optimizeResultFinder, .showInFinder)
            return input.isExcelInstalled
                ? Buttons(primary: button(.optimizeResultExcel, .openInExcel), extra: [finder, another])
                : Buttons(primary: finder, extra: [another])
        case .result?: return Buttons(primary: another, back: back)
        case .failed(let failure, let retry)?:
            switch retry {
            case .without?:
                return Buttons(primary: button(.simpleCopyFailedRetry, .retry(retry ?? .packOnly)), back: back)
            case .packOnly?:
                return Buttons(primary: button(.simpleCopyFailedRetryPackOnly, .retry(.packOnly)), back: back)
            case nil: break
            }
            switch failures.presentation(failure).action {
            case .chooseTargetAgain:
                return Buttons(primary: button(.simpleCopyFailedElsewhere, .chooseTargetAgain), back: back)
            case .reopenSource: return Buttons(primary: button(.optimizeFailureActionReopen, .reopen))
            // "Back" leads to the checkboxes: there is no plan any more
            case .repairAgain: return Buttons(primary: button(mode == .adapt ? .googleStart : .repairStart, .back))
            case .backToPlan, .confirmAgain: return Buttons(back: back)
            }
        }
    }

    private func button(_ title: UIKey, _ action: SimpleAction, isEnabled: Bool = true) -> SimpleButton {
        SimpleButton(title: string(title), action: action, isEnabled: isEnabled)
    }

    func news(_ input: SimpleChromeInput) -> String? {
        if let failure = input.excelFailure { return ExcelOpener.message(failure, localizer: localizer) }
        return switch input.notice {
        case .writeCancelled?: string(.optimizeNoticeWriteCancelled)
        case .waitForWrite?: string(.optimizeNoticeWaitForWrite)
        case nil: nil
        }
    }

    private func safeLine(_ input: SimpleChromeInput) -> String {
        // "is not changed" next to "the original file changed" would be a contradiction
        if input.step == .copy, case .failed(let failure, _)? = input.copy,
            failures.presentation(failure).action == .reopenSource
        {
            return string(.simpleCopyReadOnly)
        }
        let line = string(.simpleSafe, .literal(TextSafety.line(input.fileName)))
        guard input.step == .permissions, let total = input.screen?.total else { return line }
        let size = (total.status == .exact ? "" : "≈\u{A0}") + localizer.byteCount(total.resultSize)
        return line + " " + string(.simpleSafeWillBe, .literal(size))
    }

    // MARK: Sizes

    func sizes(_ total: PlanTotal) -> SimpleSizes {
        sizes(
            total.sizesText, saved: total.savedBytes, of: total.sourceSize,
            status: total.status == .exact ? nil : total.statusText)
    }

    private func sizes(_ result: ResultScreen) -> SimpleSizes {
        sizes(
            result.bars.map(\.text).joined(separator: " → "), saved: result.savedBytes,
            of: result.bars.first?.bytes ?? 0, status: nil)
    }

    private func sizes(_ text: String, saved: Int64, of whole: Int64, status: String?) -> SimpleSizes {
        guard saved > 0 else {
            return SimpleSizes(
                sizes: text, less: nil, status: status,
                spoken: [text, status].compactMap(\.self).joined(separator: ", "))
        }
        let amount = localizer.byteCount(saved)
        let percent = percent(saved, of: whole)
        let key: UIKey = status == nil ? .optimizeFigureSpokenSaves : .optimizeFigureSpokenRough
        return SimpleSizes(
            sizes: text, less: string(.simpleFoundLess, .literal(amount), .literal(percent)), status: status,
            spoken: text + ", " + string(key, .literal(amount + " (" + percent + ")")))
    }

    /// As on the screens of the advanced view: whole percent, "< 1 %", and never 100 % of a file that stays.
    private func percent(_ saved: Int64, of whole: Int64) -> String {
        let space = localizer.language == .ru ? "\u{A0}%" : "%"
        guard whole > 0 else { return "0" + space }
        let rounded = min((saved * 100 + whole / 2) / whole, saved < whole ? 99 : 100)
        return rounded < 1 ? "<\u{A0}1" + space : "\(rounded)" + space
    }

    private func string(_ key: UIKey, _ arguments: TextArgument...) -> String {
        localizer.string(key.rawValue, arguments)
    }
}

extension SimpleQuestion {
    fileprivate func isUseless(_ codes: Set<String>) -> Bool {
        !opportunities.isEmpty && opportunities.allSatisfy { codes.contains($0.rawValue) }
    }
}
