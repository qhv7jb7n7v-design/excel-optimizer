import Foundation
import XLCore
import XLReport

// The words of the step "Repair" and what it adds to the later steps (design 7.2). No SwiftUI. What the simple view of
// 1.1 says already, about the disk and the original, comes from `SimplePresenter`.

public struct ContentPresenter: Sendable {
    private let localizer: Localizer
    private let simple: SimplePresenter
    private let failures: ExecutionFailurePresenter

    public init(language: ReportLanguage) {
        localizer = Localizer(language: language)
        simple = SimplePresenter(language: language)
        failures = ExecutionFailurePresenter(language: language)
    }

    // MARK: The step "Repair"

    /// nil: the workbook is repaired, and the screens of the optimization follow.
    public func screen(_ input: RepairInput) -> RepairScreen? {
        switch input.state {
        case .listing:
            .working(RepairWorking(title: string(.repairListing), note: nil, fraction: nil))
        case .choosing: .choice(choice(input))
        case .working(_, let progress):
            .working(
                RepairWorking(
                    title: string(.repairWorking), note: string(.repairWorkingNote), fraction: progress.fraction))
        case .blocked(let proposal):
            .cannot(cannot(input, leftovers: proposal.leftovers, isTooMany: proposal.hasTooManyEdits))
        case .failed(_, .notRepairable(let leftovers)):
            .cannot(cannot(input, leftovers: leftovers, isTooMany: false))
        case .failed(_, .tooManyEdits): .cannot(cannot(input, leftovers: [], isTooMany: true))
        case .failed(_, let error): .stopped(stopped(error, input.questions))
        case .repaired: nil
        }
    }

    /// Why Excel may not open the workbook, as "Problems" has it: first one reason of each kind, then the same on
    /// other sheets.
    static func causes(in report: ReportScreen) -> [RepairCause] {
        let rows = report.problems.filter { $0.topic == .opening }.flatMap(\.rows)
        func cause(_ row: ReportProblemRow, _ text: String) -> RepairCause {
            RepairCause(code: FindingCode(rawValue: row.finding.code), text: text, advice: row.advice?.value)
        }
        return rows.map { cause($0, $0.wordings.first ?? $0.finding.message) }
            + rows.flatMap { row in row.wordings.dropFirst().map { cause(row, $0) } }
    }

    /// The workbook is repaired, and its figures are on their way: the repair is not over for the user yet.
    func settling(_ input: RepairInput) -> (screen: RepairScreen, chrome: SimpleChromeModel)? {
        guard case .repaired(let proposal, _) = input.state else { return nil }
        let working = RepairInput(
            fileName: input.fileName, state: .working(proposal, RepairProgress(phase: .measuring, fraction: 1)),
            answers: input.answers, causes: input.causes, questions: input.questions, isSigned: input.isSigned,
            wasCancelled: false)
        guard let screen = screen(working), let chrome = chrome(working) else { return nil }
        return (screen, chrome)
    }

    /// The step opened from the report of the advanced view: the way out of it is that report, not another workbook.
    func overReport(_ frame: SimpleChromeModel) -> SimpleChromeModel {
        let hasBack = frame.primary?.action == .back || frame.back?.action == .back
        func out(_ old: SimpleButton?) -> SimpleButton? {
            guard let old, old.action == .anotherBook else { return old }
            return hasBack ? nil : button(.simpleBack, .back)
        }
        return SimpleChromeModel(
            steps: frame.steps, current: frame.current, isDone: frame.isDone, spokenStep: frame.spokenStep,
            safeLine: frame.safeLine, notice: frame.notice, primary: out(frame.primary), back: out(frame.back),
            extra: frame.extra)
    }

    /// The corrected workbook cannot be saved after all: its file does not read back, or there is no plan for it.
    var uncheckedCopy: SimpleStopped {
        SimpleStopped(
            title: string(.simpleCopyFailedTitle), reason: string(.repairFailedUnchecked),
            assurance: string(.simpleCopyFailedSafe))
    }

    func uncheckedChrome(fileName: String) -> SimpleChromeModel {
        let steps = SimpleStep.repairCases.filter { $0 != .permissions }
        return SimpleChromeModel(
            steps: steps, current: .copy, isDone: false, spokenStep: spoken(.copy, of: steps),
            safeLine: string(.simpleSafe, .literal(TextSafety.line(fileName))), primary: button(.simpleBack, .back),
            back: button(.simpleAnother, .anotherBook))
    }

    /// The frame around `screen`; nil with it.
    public func chrome(_ input: RepairInput) -> SimpleChromeModel? {
        let another = button(.simpleAnother, .anotherBook)
        let cancel = button(.optimizeProgressCancel, .cancelWrite)
        var primary: SimpleButton?
        var back: SimpleButton?
        var notice: String?
        var isOriginalIntact = true
        switch input.state {
        case .listing, .working: back = cancel
        case .choosing:
            let blocked = blocked(input)
            primary = button(.repairStart, .next, isEnabled: blocked == nil)
            back = another
            notice = blocked ?? (input.wasCancelled ? string(.repairCancelled) : nil)
        case .blocked: primary = another
        case .failed(let proposal, .notRepairable), .failed(let proposal, .tooManyEdits):
            primary = another
            // found only for the name that was typed: another name may do
            if proposal != nil { back = button(.simpleBack, .back) }
        case .failed(let proposal, let error):
            if case .execution(let failure) = error, failures.presentation(error: failure).action == .reopenSource {
                primary = button(.optimizeFailureActionReopen, .reopen)
                isOriginalIntact = false
            } else if proposal == nil {
                primary = another  // there are no checkboxes to go back to
            } else {
                primary = button(.simpleBack, .back)
                back = another
            }
        case .repaired: return nil
        }
        let safe =
            isOriginalIntact
            ? string(.simpleSafe, .literal(TextSafety.line(input.fileName))) : string(.simpleCopyReadOnly)
        return SimpleChromeModel(
            steps: SimpleStep.repairCases, current: .repair, isDone: false,
            spokenStep: spoken(.repair, of: SimpleStep.repairCases), safeLine: safe, notice: notice, primary: primary,
            back: back)
    }

    /// Why "Repair the Workbook" is off: a wrong name comes before the number of the ticks.
    private func blocked(_ input: RepairInput) -> String? {
        for name in input.questions.flatMap(\.names) {
            if let problem = name.problem { return words(problem) }
        }
        let left =
            input.questions.count { !input.answers.accepted.contains($0.kind) }
            + (input.isSigned && !input.answers.signatureAccepted ? 1 : 0)
        return left == 0 ? nil : string(.repairLeft, number(left))
    }

    private func choice(_ input: RepairInput) -> RepairChoiceScreen {
        let count = input.causes.count
        let limit = RepairChoiceScreen.causeLimit
        return RepairChoiceScreen(
            title: string(.repairTitle),
            lead: count > 1 ? string(.repairLeadMany, number(count)) : string(.repairLeadOne),
            // the advice of "Problems" is how to do without us
            causes: input.causes.prefix(limit).enumerated().map { SimpleItem(id: $0.offset, title: $0.element.text) },
            moreCauses: count > limit ? string(.repairMore, number(count - limit)) : nil,
            section: string(.repairSection), hint: string(.repairHint), signature: signature(input),
            rows: input.questions.map { row($0, isOn: input.answers.accepted.contains($0.kind)) },
            footer: string(.repairKeep))
    }

    private func signature(_ input: RepairInput) -> SimpleQuestionRow? {
        guard input.isSigned else { return nil }
        let (title, text) = (string(.simpleQSignedTitle), string(.simpleQSignedText))
        return SimpleQuestionRow(
            id: "signature", title: title, text: text, isOn: input.answers.signatureAccepted, isRequired: true,
            spoken: title + ". " + text)
    }

    private func row(_ question: RepairQuestion, isOn: Bool) -> RepairRow {
        let count = question.changes.count
        let text = ([question.kind.words.map { string($0.text) }] + question.additions.map(words))
            .compactMap(\.self).joined(separator: " ")
        return RepairRow(
            id: question.kind, title: title(question.kind, count: count), text: text, isOn: isOn,
            spoken: string(.repairSpoken, .literal(name(question.kind)), .literal(text), number(count)),
            names: question.names.map(field),
            list: list(
                shownChanges(question), title: string(.repairListShow, number(count)),
                canSave: question.kind == .longText || count > RepairList.rowLimit))
    }

    private func title(_ kind: ConsentKind, count: Int) -> String {
        kind.words.map { string($0.title, number(count)) } ?? kind.rawValue
    }

    /// The title without its number, to name the checkbox inside a sentence.
    private func name(_ kind: ConsentKind) -> String {
        let title = title(kind, count: 0)
        return title.hasSuffix(": 0") ? String(title.dropLast(3)) : title
    }

    private func words(_ addition: RepairAddition) -> String? {
        switch addition {
        case .recalculates: string(.repairQAlsoRecalculates)
        case .formulaMacros: string(.repairQAlsoFormulaMacros)
        case .mention(let kind, let oldName):
            kind.words.map { string($0, .literal(TextSafety.line(oldName))) }
        }
    }

    private func field(_ name: RepairSheetName) -> RepairNameField {
        RepairNameField(
            id: name.sheet, label: string(.repairNameLabel), text: name.typed, error: name.problem.map(words),
            spoken: string(.repairNameLabelOf, .literal(TextSafety.line(name.oldName))))
    }

    private func words(_ problem: SheetNameProblem) -> String {
        if case .tooLong(let length) = problem { return string(problem.words, number(length)) }
        return string(problem.words)
    }

    // MARK: The list of changes

    private func list(_ changes: [RepairChange], title: String, canSave: Bool) -> RepairList {
        let hidden = changes.count - RepairList.rowLimit
        return RepairList(
            title: title, rows: changes.prefix(RepairList.rowLimit).map(row),
            more: hidden > 0 ? string(.repairListMore, number(hidden)) : nil,
            save: canSave
                ? RepairSaveButton(title: string(.repairListSave), warning: string(.repairListWarning)) : nil)
    }

    /// A name that may not be used is not what the sheet will be called.
    private func shownChanges(_ question: RepairQuestion) -> [RepairChange] {
        let wrong = Set(question.names.filter { $0.problem != nil }.map(\.sheet))
        return question.changes.map { change in
            guard case .sheet(let sheet, _) = change.place, wrong.contains(sheet) else { return change }
            return RepairChange(
                id: change.id, place: change.place, before: change.before, after: .content("\u{2014}"),
                loss: change.loss)
        }
    }

    private static let russianErrors = [
        "#NUM!": "#ЧИСЛО!", "#N/A": "#Н/Д", "#DIV/0!": "#ДЕЛ/0!", "#REF!": "#ССЫЛКА!", "#NAME?": "#ИМЯ?",
        "#VALUE!": "#ЗНАЧ!", "#NULL!": "#ПУСТО!",
    ]

    /// The value of a cell as Excel of this language shows it; the file has the English one.
    private func shownAfter(_ change: RepairChange) -> String {
        if localizer.language == .ru, [.notNumber, .badAddress].contains(change.id.kind),
            case .content(let text) = change.after, let error = Self.russianErrors[text]
        {
            return error
        }
        return shown(change.after)
    }

    private func row(_ change: RepairChange) -> RepairListRow {
        let (place, before, after) = (words(change.place), shown(change.before), shownAfter(change))
        var whole: RepairWholeText?
        if case .long(let text) = change.before {
            whole = RepairWholeText(title: string(.repairListWholeText), text: TextSafety.sanitized(text))
        }
        return RepairListRow(
            id: change.id, place: place, beforeTitle: string(.repairListWas), before: before,
            afterTitle: string(.repairListWill), after: after, whole: whole,
            spoken: string(.repairListSpoken, .literal(place), .literal(before), .literal(after)))
    }

    private func shown(_ text: RepairText) -> String {
        switch text {
        case .content(let text): text.isEmpty ? string(.repairWasEmptyHeading) : TextSafety.sanitized(text)
        case .described(let key): string(key)
        case .long(let text): string(.repairListCharacters, number(text.utf16.count))
        case .cut(let text):
            string(.repairListFirstCharacters, number(text.utf16.count), .literal(tail(text)))
        }
    }

    /// The last whole words of a text that was cut.
    private func tail(_ text: String) -> String {
        let end = TextSafety.line(String(text.suffix(40))).trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count > 40, let space = end.firstIndex(of: " "), end.index(after: space) < end.endIndex else {
            return end
        }
        return String(end[end.index(after: space)...])
    }

    private func words(_ place: ContentPlace) -> String {
        func line(_ text: SensitiveText) -> TextArgument { .literal(TextSafety.line(text.value)) }
        switch place {
        case .cells(_, let name, let range, _): return string(.repairPlaceCells, line(name), .literal(address(range)))
        case .sheet(_, let name): return string(.repairPlaceSheet, line(name))
        case .name(let name): return string(.repairPlaceName, line(name))
        case .table(let name): return string(.repairPlaceTable, line(name))
        case .pivotTable(let name): return string(.repairPlacePivot, line(name))
        case .part, .workbook: return string(.repairPlaceWorkbook)
        }
    }

    private func address(_ range: CellArea) -> String {
        let first = CellAddress(row: range.firstRow, column: range.firstColumn)?.description ?? ""
        let last = CellAddress(row: range.lastRow, column: range.lastColumn)?.description ?? ""
        return first == last ? first : first + ":" + last
    }

    /// What "Save the List…" writes: all the changes of all the checkboxes, the texts as they are in the workbook.
    public func listFile(_ input: RepairInput) -> RepairListFile {
        func whole(_ text: RepairText) -> String {
            switch text {
            case .content(let text), .long(let text), .cut(let text): text
            case .described(let key): string(key)
            }
        }
        let name = (TextSafety.line(input.fileName) as NSString).deletingPathExtension
        return RepairListFile(
            name: string(.repairListFileName, .literal(name)),
            header: [.repairListColumnPlace, .repairListWas, .repairListWill, .repairListColumnLoss].map { string($0) },
            records: input.questions.flatMap(shownChanges).map { change in
                [words(change.place), whole(change.before), whole(change.after), string(change.loss.words)]
            })
    }

    // MARK: No repair

    private static let placeLimit = 5

    private func cannot(_ input: RepairInput, leftovers: [ContentLeftover], isTooMany: Bool) -> RepairCannotScreen {
        var obstacles: [(title: String, text: String)] = []
        var groups: [(first: ContentLeftover, places: [ContentPlace])] = []
        for leftover in leftovers {
            // a cause may stay for two reasons, and those have different words
            if let index = groups.firstIndex(where: {
                $0.first.cause == leftover.cause && $0.first.words.advice == leftover.words.advice
            }) {
                if !groups[index].places.contains(leftover.place) { groups[index].places.append(leftover.place) }
            } else {
                groups.append((leftover, [leftover.place]))
            }
        }
        for group in groups { obstacles.append(obstacle(group.first, group.places, input.causes)) }
        if isTooMany { obstacles.append((string(.repairCantTooMany), string(.repairCantTooManyAdvice))) }
        // too many places: what we could fix alone is no news
        let ours = isTooMany ? [] : input.questions
        return RepairCannotScreen(
            title: string(.repairCantTitle), lead: string(.repairCantLead),
            obstacles: obstacles.enumerated().map {
                SimpleItem(id: $0.offset, title: $0.element.title, text: $0.element.text)
            },
            next: string(ours.isEmpty ? .repairCantNext : .repairCantNextOurs),
            ours: ours.isEmpty
                ? nil
                : SimpleDisclosure(
                    title: string(.repairCantOurs, number(ours.count)),
                    items: ours.enumerated().map { index, question in
                        SimpleItem(id: index, title: title(question.kind, count: question.changes.count))
                    }))
    }

    private func obstacle(
        _ leftover: ContentLeftover, _ places: [ContentPlace], _ causes: [RepairCause]
    ) -> (title: String, text: String) {
        let own = leftover.words
        let found = causes.filter { $0.code == leftover.cause }
        // the words of a finding have their places already
        if own.title == nil, !found.isEmpty {
            let advice = found.compactMap(\.advice).first
            return (
                found.map(\.text).joined(separator: " "),
                [string(own.advice), advice].compactMap(\.self).joined(separator: " ")
            )
        }
        let title = string(own.title ?? .repairTitle)
        let named = places.filter {
            switch $0 {
            case .part, .workbook: false
            default: true
            }
        }
        guard !named.isEmpty else { return (title, string(own.advice)) }
        var list = named.prefix(Self.placeLimit).map(words).joined(separator: "; ")
        if named.count > Self.placeLimit {
            list += ". " + string(.repairCantMore, number(named.count - Self.placeLimit))
        }
        return (title + ": " + list, string(own.advice))
    }

    // MARK: Errors

    private func stopped(_ error: ContentError, _ questions: [RepairQuestion]) -> SimpleStopped {
        let reason: String
        switch error {
        // "choose another place" of 1.1 is no help here: nobody has chosen the place of the temporary file
        case .execution(.diskFull(let needed, let available)):
            reason = string(
                .repairFailedDiskFull, .literal(localizer.byteCount(needed)),
                .literal(localizer.byteCount(available)))
        case .execution(.replacementDirectoryUnavailable): reason = string(.repairFailedTemporary)
        case .execution(let failure):
            // the disk and the original, in the words of 1.1
            if case .stopped(let stopped) = simple.copy(
                .failed(.execution(failure), retry: nil), plan: nil, hasMacros: false)
            {
                return stopped
            }
            reason = failures.presentation(error: failure).body
        case .contentCheckFailed(let report):
            let culprit = report.failures.lazy.compactMap(\.culprit).first
            let question = questions.first { $0.changes.contains { $0.id == culprit } }
            reason =
                question.map { string(.repairFailedAfter, .literal(name($0.kind))) } ?? string(.repairFailedUnknown)
        case .auditFailed(let failures):
            let remains = failures.contains { if case .causeRemains = $0 { true } else { false } }
            reason = string(remains ? .repairFailedRemains : .repairFailedUnchecked)
        // the other two have screens of their own, see `screen`
        case .proposalFailed, .invalidFix, .nothingToFix, .consentMissing, .confirmationMissing, .invalidSheetName,
            .notRepairable, .tooManyEdits, .cancelled:
            reason = string(.repairFailedList)
        }
        return SimpleStopped(
            title: string(.simpleCopyFailedTitle), reason: reason, assurance: string(.simpleCopyFailedSafe))
    }

    // MARK: After the repair

    /// The frame of a later step, as `SimplePresenter` made it, with the steps of a repaired workbook. `asks`: there is
    /// something to ask after the repair.
    func chrome(repaired frame: SimpleChromeModel, step: SimpleStep, asks: Bool) -> SimpleChromeModel {
        let steps = SimpleStep.repairCases.filter { $0 != .permissions || asks || step == .permissions }
        var notice = frame.notice
        if step == .permissions, notice == nil { notice = string(.repairNotSaved) }
        return SimpleChromeModel(
            steps: steps, current: step, isDone: frame.isDone, spokenStep: spoken(step, of: steps),
            safeLine: frame.safeLine, notice: notice, primary: frame.primary, back: frame.back, extra: frame.extra)
    }

    /// "Now save the copy". `sizes`: from the workbook the person opened, not from the corrected file.
    func ready(sizes: SimpleSizes) -> RepairReadyScreen {
        RepairReadyScreen(
            title: string(.repairReadyTitle), sizes: sizes,
            lines: [SimpleLine(text: string(.repairNotSaved)), SimpleLine(text: string(.repairReadyNothingMore))])
    }

    /// `notice`: a write was cancelled. `isChecking`: the figures or the check are still to come.
    func readyChrome(fileName: String, isChecking: Bool, notice: String? = nil) -> SimpleChromeModel {
        let steps = SimpleStep.repairCases.filter { $0 != .permissions }
        return SimpleChromeModel(
            steps: steps, current: .copy, isDone: false, spokenStep: spoken(.copy, of: steps),
            safeLine: string(.simpleSafe, .literal(TextSafety.line(fileName))),
            notice: isChecking ? string(.optimizeHintChecking) : notice,
            primary: button(.simpleSave, .save, isEnabled: !isChecking), back: button(.simpleBack, .back))
    }

    /// The result of 1.1 with what the repair has changed. Its check compared the copy with the corrected workbook, so
    /// what it says about the values gives way to our words; its warnings stay.
    func saved(_ saved: SimpleSaved, input: RepairInput) -> SimpleSaved {
        let changes = input.questions.flatMap(\.changes)
        // also "the cells were not changed", which is true of the corrected workbook only
        let intact = string(.simpleCopyDoneSource)
        let rest = saved.lines.filter {
            $0.kind == .passed ? $0.text == intact : $0.text != string(.optimizeResultNotExcel)
        }
        var lines = [
            SimpleLine(kind: .passed, text: string(.repairDoneFixed, number(max(input.causes.count, 1))))
        ]
        if !rest.contains(where: { $0.kind == .warning }) {
            lines.append(SimpleLine(kind: .passed, text: string(.repairDoneSame)))
        }
        if input.questions.contains(where: { $0.kind == .longText }) {
            lines.append(SimpleLine(kind: .passed, text: string(.repairDoneLongText)))
        }
        lines += rest.filter { $0.kind != .plain }
        lines.append(SimpleLine(text: string(.repairDoneTry)))
        lines += rest.filter { $0.kind == .plain }
        return SimpleSaved(
            title: string(.repairDoneTitle), fileName: saved.fileName, sizes: saved.sizes, lines: lines,
            details: saved.details,
            repair: RepairSavedPart(
                list: list(changes, title: string(.repairDoneChanges, number(changes.count)), canSave: true),
                advice: SimpleDisclosure(
                    title: string(.repairDoneStillClosed),
                    items: [SimpleItem(id: 0, title: "", text: string(.repairDoneStillClosedText))])))
    }

    // MARK: Pieces

    private func spoken(_ step: SimpleStep, of steps: [SimpleStep]) -> String {
        string(
            .simpleStepSpoken, number((steps.firstIndex(of: step) ?? 0) + 1), number(steps.count),
            .literal(string(step.title)))
    }

    private func button(_ title: UIKey, _ action: SimpleAction, isEnabled: Bool = true) -> SimpleButton {
        SimpleButton(title: string(title), action: action, isEnabled: isEnabled)
    }

    private func number(_ value: Int) -> TextArgument { .integer(Int64(value)) }

    private func string(_ key: UIKey, _ arguments: TextArgument...) -> String {
        localizer.string(key.rawValue, arguments)
    }
}
