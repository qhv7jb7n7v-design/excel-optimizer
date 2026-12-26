import Foundation
import XLCore
import XLReport

// The words of the step "Repair" and what it adds to the later steps (design 7.2). No SwiftUI. What the simple view of
// 1.1 says already, about the disk and the original, comes from `SimplePresenter`.

public struct ContentPresenter: Sendable {
    private let localizer: Localizer
    private let content: ContentWording
    private let simple: SimplePresenter
    private let failures: ExecutionFailurePresenter
    private let mode: ContentMode

    /// `mode`: `RepairInput.mode` of the moment.
    public init(language: ReportLanguage, mode: ContentMode = .repair) {
        self.mode = mode
        localizer = Localizer(language: language)
        content = ContentWording(language: language)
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
            extra: frame.extra, mode: frame.mode)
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
            back: button(.simpleAnother, .anotherBook), mode: mode)
    }

    /// The frame around `screen`; nil with it.
    public func chrome(_ input: RepairInput) -> SimpleChromeModel? {
        let another = input.isOptional ? button(.simpleBack, .back) : button(.simpleAnother, .anotherBook)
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
            if proposal != nil, !input.isOptional { back = button(.simpleBack, .back) }
        case .failed(let proposal, let error):
            if case .execution(let failure) = error, failures.presentation(error: failure).action == .reopenSource {
                primary = button(.optimizeFailureActionReopen, .reopen)
                isOriginalIntact = false
            } else if proposal == nil {
                primary = another  // there are no checkboxes to go back to
            } else {
                primary = button(.simpleBack, .back)
                back = button(.simpleAnother, .anotherBook)
            }
        case .repaired: return nil
        }
        let safe =
            isOriginalIntact
            ? string(.simpleSafe, .literal(TextSafety.line(input.fileName))) : string(.simpleCopyReadOnly)
        return SimpleChromeModel(
            steps: SimpleStep.repairCases, current: .repair, isDone: false,
            spokenStep: spoken(.repair, of: SimpleStep.repairCases), safeLine: safe, notice: notice, primary: primary,
            back: back, mode: mode)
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
            title: string(.repairTitle), isWarning: count > 0 || mode == .repair, lead: lead(input),
            // the advice of "Problems" is how to do without us
            causes: input.causes.prefix(limit).enumerated().map { SimpleItem(id: $0.offset, title: $0.element.text) },
            moreCauses: count > limit ? string(.repairMore, number(count - limit)) : nil,
            section: string(.repairSection), hint: string(.repairHint),
            also: also(input.questions),
            signature: signature(input),
            rows: input.questions.map {
                row(
                    $0, isOn: input.answers.accepted.contains($0.kind), isRevised: input.revised.contains($0.kind))
            },
            formulas: formulas(input.questions.lazy.flatMap { $0.changes.prefix(RepairList.rowLimit) }),
            about: about(input.questions),
            notes: notes(input, title: .googleNotesTitle, hasSave: input.questions.contains(where: Self.savesList)),
            footer: input.leavesGoogle ? string(.repairKeep) + " " + string(.googleLater) : string(.repairKeep),
            attention: input.attention)
    }

    private func lead(_ input: RepairInput) -> String {
        let count = input.causes.count
        guard mode == .adapt else {
            return count > 1 ? string(.repairLeadMany, number(count)) : string(.repairLeadOne)
        }
        if count > 0 { return string(.googleLeadClosed) }
        let isFrozen = input.questions.allSatisfy { $0.changes.allSatisfy { Self.frozen.contains($0.id.kind) } }
        // "we will correct this" is not true of the places under "Have a look yourself"
        return string(isFrozen ? .googleLeadFrozen : input.notes.isEmpty ? .googleLeadOpens : .googleLeadOpensPartly)
    }

    private static let frozen: Set<FixKind> = [.frozenFormula, .frozenError, .frozenResult]

    private func also(_ questions: [RepairQuestion]) -> RepairAlso? {
        let additions = questions.lazy.flatMap(\.additions)
        let lines = [RepairAddition.recalculates, .newExcel, .formulaMacros].filter(additions.contains)
            .compactMap(words)
        return lines.isEmpty ? nil : RepairAlso(title: string(.repairAlso), lines: lines)
    }

    /// Why the formulas do not look as they do in Excel: the language, and the marks of the file.
    private func formulas(_ changes: some Sequence<RepairChange>) -> SimpleDisclosure? {
        let words = formulaWords(changes)
        guard !words.isEmpty else { return nil }
        return SimpleDisclosure(
            title: string(.repairFormulasWhy),
            items: words.enumerated().map { SimpleItem(id: $0.offset, title: "", text: $0.element) })
    }

    private func about(_ questions: [RepairQuestion]) -> SimpleDisclosure? {
        guard questions.contains(where: { $0.changes.contains { Self.frozen.contains($0.id.kind) } }) else {
            return nil
        }
        return SimpleDisclosure(
            title: string(.googleFrozenWhat),
            items: [.googleFrozenWhatText, .googleFrozenWhatRefresh].enumerated().map {
                SimpleItem(id: $0.offset, title: "", text: string($0.element))
            })
    }

    /// The places nobody changes, one remark over those it is about. `hasSave`: the list can be saved already.
    private func notes(_ input: RepairInput, title: UIKey, hasSave: Bool) -> RepairNotes? {
        let notes = input.notes
        guard !notes.isEmpty else { return nil }
        let groups = ContentWording.grouped(notes).enumerated().map { index, group in
            // one note may be an area with all the places after the first thousand
            let hidden = Self.cells(group.notes.dropFirst(RepairNotes.placeLimit).map(\.place))
            return RepairNotes.Group(
                id: index, title: localizer.string(group.key + ".title"), text: localizer.string(group.key + ".text"),
                places: group.notes.prefix(RepairNotes.placeLimit).map(place),
                more: hidden > 0 ? string(.googleNotesMore, number(hidden)) : nil)
        }
        return RepairNotes(
            title: string(title, number(Self.cells(notes.map(\.place)))), lead: string(.googleNotesLead),
            groups: groups,
            save: hasSave || groups.allSatisfy { $0.more == nil } ? nil : saveButton)
    }

    /// Something that is not of cells counts as one.
    private static func cells(_ places: some Sequence<ContentPlace>) -> Int {
        places.reduce(0) { sum, place in
            if case .cells(_, _, _, let count) = place { sum + count } else { sum + 1 }
        }
    }

    private func place(_ note: ContentNote) -> String {
        let place = content.place(note.place)
        guard let formula = note.formula?.value else { return place }
        let line = TextSafety.line(String(formula.prefix(Self.formulaLimit + 1)))
        return place + ": " + (line.count > Self.formulaLimit ? line.prefix(Self.formulaLimit) + "\u{2026}" : line)
    }

    private static let formulaLimit = 120

    private var saveButton: RepairSaveButton {
        RepairSaveButton(title: string(.repairListSave), warning: string(.repairListWarning))
    }

    private static func savesList(_ question: RepairQuestion) -> Bool {
        question.kind == .longText || question.changes.count > RepairList.rowLimit
    }

    /// Said when the screen comes back by itself; nil: there is nothing to look at.
    func attentionWords(_ input: RepairInput) -> String? {
        switch input.attention {
        case .question(let kind):
            name(kind, input.questions.first { $0.kind == kind }?.mode ?? mode) + ". " + string(.repairRevised)
        case .name(let sheet):
            input.questions.lazy.flatMap(\.names).first { $0.sheet == sheet }.flatMap { name in
                name.problem.map { field(name).spoken + ". " + words($0) }
            }
        case nil: nil
        }
    }

    private func signature(_ input: RepairInput) -> SimpleQuestionRow? {
        guard input.isSigned else { return nil }
        let (title, text) = (string(.simpleQSignedTitle), string(.simpleQSignedText))
        return SimpleQuestionRow(
            id: "signature", title: title, text: text, isOn: input.answers.signatureAccepted, isRequired: true,
            spoken: title + ". " + text)
    }

    private func row(_ question: RepairQuestion, isOn: Bool, isRevised: Bool) -> RepairRow {
        let count = question.changes.count
        let list = list(
            shownChanges(question, limit: RepairList.rowLimit), count: count,
            title: string(.repairListShow, number(count)),
            canSave: Self.savesList(question),
            // of a single change, the checkbox over it has said that
            notes: count > 1, explains: false,
            consequences: question.changes.lazy.dropFirst(RepairList.rowLimit).map(\.consequences))
        // what is in sight needs no word that it is there
        let additions = question.additions.filter { !$0.isOfCopy && ($0 != .places || !list.isInSight) }
        let text = ([string(question.kind.words(question.mode).text)] + additions.map(words))
            .compactMap(\.self).joined(separator: " ")
        return RepairRow(
            id: question.kind, title: title(question), text: text, isOn: isOn,
            spoken: string(
                .repairSpoken, .literal(name(question.kind, question.mode)), .literal(text),
                number(Self.count(question))),
            notice: isRevised ? string(.repairRevised) : nil, names: question.names.map(field),
            list: list)
    }

    private func title(_ question: RepairQuestion) -> String {
        title(question.kind, question.mode, count: Self.count(question))
    }

    /// The N of the title: the changes, and where the title is about cells, the cells. Google repeats one formula or one
    /// mark in thousands of them, and that is one change.
    private static func count(_ question: RepairQuestion) -> Int {
        question.kind == .record && question.mode == .adapt
            ? cells(question.changes.lazy.flatMap { [$0.place] + $0.alsoAt }) : question.changes.count
    }

    private func title(_ kind: ConsentKind, _ mode: ContentMode, count: Int) -> String {
        string(kind.words(mode).title, number(count))
    }

    /// The title without its number, to name the checkbox inside a sentence.
    private func name(_ kind: ConsentKind, _ mode: ContentMode) -> String {
        let title = title(kind, mode, count: 0)
        return title.hasSuffix(": 0") ? String(title.dropLast(3)) : title
    }

    private func words(_ addition: RepairAddition) -> String? {
        switch addition {
        case .recalculates: string(.repairQAlsoRecalculates)
        case .references(let count): string(.repairQAlsoReferences, number(count))
        case .formulaMacros: string(.repairQAlsoFormulaMacros)
        case .mention(let kind, let oldName):
            kind.words.map { string($0, .literal(TextSafety.line(oldName))) }
        case .newExcel: string(.googleQAlsoNewExcel)
        case .places: string(.googleQPlaces)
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

    /// `changes`: at least the first `rowLimit` of `count`; of the rest only the `consequences` are looked at.
    /// `explains`: nothing else on the screen says why formulas look as they do.
    private func list(
        _ changes: [RepairChange], count: Int, title: String, canSave: Bool, notes: Bool = true, explains: Bool = true,
        consequences rest: some Sequence<Set<ContentConsequence>>
    ) -> RepairList {
        let shown = changes.prefix(RepairList.rowLimit)
        let hidden = count - RepairList.rowLimit
        let words =
            (explains ? formulaWords(shown) : [])
            + (shown.contains(where: Self.showsNumber) ? [string(.googleListNumbers)] : [])
        let said = shown.reduce(into: Set<ContentConsequence>()) { $0.formUnion($1.consequences) }
        let unsaid = rest.reduce(into: Set<ContentConsequence>()) { $0.formUnion($1) }.subtracting(said)
        return RepairList(
            title: title, hint: words.isEmpty ? nil : words.joined(separator: " "),
            rows: shown.map { row($0, notes: notes) },
            more: hidden > 0 ? string(.repairListMore, number(hidden)) : nil,
            moreConsequences: self.words(unsaid), save: canSave ? saveButton : nil)
    }

    private func formulaWords(_ changes: some Sequence<RepairChange>) -> [String] {
        var isForeign = false
        var hasPrefix = false
        for change in changes {
            isForeign = isForeign || localizer.language == .ru && Self.showsFormula(change)
            hasPrefix = hasPrefix || [change.before, change.after].contains(where: Self.showsPrefix)
        }
        return [isForeign ? string(.repairListAsInFile) : nil, hasPrefix ? string(.googleListPrefix) : nil]
            .compactMap(\.self)
    }

    private func words(_ consequences: Set<ContentConsequence>) -> [String] {
        ContentConsequence.allCases.filter(consequences.contains).map {
            localizer.string("ui.google.at.\($0.rawValue)")
        }
    }

    private static func showsPrefix(_ text: RepairText?) -> Bool {
        guard case .content(let text)? = text else { return false }
        return ["_xlfn.", "_xlws.", "_xlpm."].contains { text.contains($0) }
    }

    /// Of a function, or of several arguments: an address looks the same in every language.
    private static func showsFormula(_ change: RepairChange) -> Bool {
        // these come without the sign
        let isBare =
            [.argumentCount, .nameWithoutSheet, .badAddress].contains(change.id.kind) || change.id.kind.mode == .adapt
        guard isBare else {
            // a text of a cell may begin with the sign too, but it has a kind of its own
            return change.id.kind != .longText
                && [change.before, change.after].contains { text in
                    if case .content(let text) = text { text.hasPrefix("=") && text.contains("(") } else { false }
                }
        }
        if case .content(let text) = change.before { return text.contains("(") || text.contains(",") }
        return false
    }

    /// A name that may not be used is not what the sheet will be called.
    private func shownChanges(_ question: RepairQuestion, limit: Int = .max) -> [RepairChange] {
        let wrong = Set(question.names.filter { $0.problem != nil }.map(\.sheet))
        return question.changes.prefix(limit).map { change in
            guard case .sheet(let sheet, _) = change.place, wrong.contains(sheet) else { return change }
            return RepairChange(
                id: change.id, place: change.place, alsoAt: change.alsoAt, before: change.before,
                after: .content("\u{2014}"), loss: change.loss, references: change.references, values: change.values,
                consequences: change.consequences)
        }
    }

    private static let russianErrors = [
        "#NUM!": "#ЧИСЛО!", "#N/A": "#Н/Д", "#DIV/0!": "#ДЕЛ/0!", "#REF!": "#ССЫЛКА!", "#NAME?": "#ИМЯ?",
        "#VALUE!": "#ЗНАЧ!", "#NULL!": "#ПУСТО!",
    ]

    /// The value of a cell as Excel of this language shows it; the file has the English one.
    private func shownAfter(_ change: RepairChange) -> String {
        if let values = shownValues(change) { return values }
        if localizer.language == .ru, [.notNumber, .badAddress, .frozenError].contains(change.id.kind),
            case .content(let text) = change.after, let error = Self.russianErrors[text]
        {
            return error
        }
        return shown(change.after)
    }

    /// The values as cells show them: `TRUE` and the point of the file are other signs in another language. A number is
    /// that of the file: whether it is a date, only the format of the cell knows.
    private func shownValues(_ change: RepairChange) -> String? {
        guard !change.values.isEmpty else { return nil }
        // one text is shown like any other: with all of it at hand
        if change.values.count == 1, Self.cells(CollectionOfOne(change.place)) == 1, case .text = change.values[0] {
            return nil
        }
        let shown = change.values.map(cellText)
        let isAll = shown.count >= Self.cells(CollectionOfOne(change.place))
        return shown.joined(separator: "; ") + (isAll ? "" : "; \u{2026}")
    }

    private func cellText(_ value: ContentValue) -> String {
        let isRussian = localizer.language == .ru
        switch value {
        case .number(let text): return numberText(text)
        case .boolean(let value):
            return isRussian ? (value ? "ИСТИНА" : "ЛОЖЬ") : (value ? "TRUE" : "FALSE")
        case .error(let text): return isRussian ? Self.russianErrors[text] ?? text : text
        case .text(let text):
            guard !text.value.isEmpty else { return string(.googleListEmptyText) }
            let head = text.value.prefix(Self.valueLimit)
            return TextSafety.line(String(head)) + (head.endIndex < text.value.endIndex ? "\u{2026}" : "")
        }
    }

    /// Of one of several values in a row.
    private static let valueLimit = 40

    /// `25.300000000000001` of a file is 25.3: the same number, written in the fewest digits.
    private func numberText(_ text: String) -> String {
        guard let number = Double(text), number.isFinite else { return sanitized(text) }
        var shown = "\(number)".uppercased()
        if shown.hasSuffix(".0") { shown.removeLast(2) }
        return localizer.language == .ru ? shown.replacing(".", with: ",") : shown
    }

    /// A number in place of a formula may be a date or a sum of money.
    private static func showsNumber(_ change: RepairChange) -> Bool {
        if !change.values.isEmpty {
            return change.values.contains { if case .number = $0 { true } else { false } }
        }
        // the repair does not say what the value is
        guard change.id.kind == .badAddress, case .content(let text) = change.after else { return false }
        return Double(text) != nil
    }

    private func row(_ change: RepairChange, notes: Bool) -> RepairListRow {
        let (place, before, after) = (content.place(change.place), shown(change.before), shownAfter(change))
        let note: String? =
            if !notes {
                nil
            } else if change.references > 0 {
                string(.repairQAlsoReferences, number(change.references))
            } else {
                content.change(change.id.kind)
            }
        let others: RepairOtherPlaces? =
            change.alsoAt.isEmpty
            ? nil
            : RepairOtherPlaces(
                title: string(.repairListOtherSheets, number(change.alsoAt.count)),
                places: change.alsoAt.map(content.place))
        let consequences = words(change.consequences)
        return RepairListRow(
            id: change.id, place: place, others: others, beforeTitle: string(.repairListWas), before: before,
            afterTitle: string(.repairListWill), after: after, note: note,
            consequences: consequences,
            wholes: [
                whole(change.before, .repairListWholeBefore), whole(change.after, .repairListWholeAfter),
            ].compactMap(\.self),
            spoken: ([string(.repairListSpoken, .literal(place), .literal(before), .literal(after)), note]
                .compactMap(\.self) + consequences).joined(separator: " "))
    }

    private func shown(_ text: RepairText) -> String {
        switch text {
        case .content(let text): text.isEmpty ? string(.repairWasEmptyHeading) : Self.short(text) ?? sanitized(text)
        case .described(let key): string(key)
        case .long(let text): string(.repairListCharacters, number(text.utf16.count))
        case .cut(let text):
            string(.repairListFirstCharacters, number(text.utf16.count), .literal(tail(text)))
        }
    }

    private func sanitized(_ text: String) -> String { TextSafety.sanitized(text) }

    /// All of what is not all in the row: it can be read before the tick.
    private func whole(_ text: RepairText, _ title: UIKey) -> RepairWholeText? {
        switch text {
        case .described: nil
        case .content(let text): Self.short(text) == nil ? nil : RepairWholeText(title: string(title), content: text)
        case .long(let text), .cut(let text): RepairWholeText(title: string(title), content: text)
        }
    }

    private static let lineLimit = 10
    /// A `Text` of more takes a page, and one of a million characters stops the window.
    private static let characterLimit = 1_000

    /// The beginning of a text with too many lines or characters for a row; nil: it is shown as it is.
    static func short(_ text: String) -> String? {
        let head = text.prefix(characterLimit)
        // of the whole text, without a copy of it
        let lines = text.utf8.reduce(1) { $1 == UInt8(ascii: "\n") ? $0 + 1 : $0 }
        guard head.endIndex < text.endIndex || lines > lineLimit else { return nil }
        let shown = head.split(separator: "\n", maxSplits: lineLimit, omittingEmptySubsequences: false)
            .prefix(lineLimit).joined(separator: "\n")
        guard lines > lineLimit else { return TextSafety.sanitized(shown) + "\u{2026}" }
        return TextSafety.sanitized(shown) + "\n\u{2026} (\(lines))"
    }

    /// The last whole words of a text that was cut.
    private func tail(_ text: String) -> String {
        let last = text.suffix(40)
        let end = TextSafety.line(String(last)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard last.startIndex > text.startIndex, let space = end.firstIndex(of: " "),
            end.index(after: space) < end.endIndex
        else {
            return end
        }
        return String(end[end.index(after: space)...])
    }

    /// What "Save the List…" writes: all the changes of all the checkboxes, the texts as they are in the workbook.
    public func listFile(_ input: RepairInput) -> ContentListFile {
        func whole(_ text: RepairText) -> String? {
            switch text {
            case .content(let text), .long(let text), .cut(let text): text
            case .described: nil
            }
        }
        let rows = input.questions.flatMap { shownChanges($0) }.map { change in
            ContentListRow(
                kind: change.id.kind, place: change.place, alsoAt: change.alsoAt, before: whole(change.before),
                after: whole(change.after), loss: change.loss)
        }
        let isGoogle = !input.notes.isEmpty || rows.contains { $0.kind.mode == .adapt }
        return isGoogle
            ? ContentListFile(adapting: rows, notes: input.notes, of: input.fileName, language: localizer.language)
            : ContentListFile(rows, of: input.fileName, language: localizer.language)
    }

    // MARK: No repair

    private static let placeLimit = 5

    private func cannot(_ input: RepairInput, leftovers: [ContentLeftover], isTooMany: Bool) -> RepairCannotScreen {
        var obstacles: [(title: String, text: String)] = []
        var groups: [(first: ContentLeftover, places: [ContentPlace], known: Set<ContentPlace>)] = []
        for leftover in leftovers {
            // a cause may stay for two reasons, and those have different words
            if let index = groups.firstIndex(where: {
                $0.first.cause == leftover.cause && $0.first.words.advice == leftover.words.advice
            }) {
                if groups[index].known.insert(leftover.place).inserted {
                    groups[index].places.append(leftover.place)
                }
            } else {
                groups.append((leftover, [leftover.place], [leftover.place]))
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
                        SimpleItem(id: index, title: title(question))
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
        var list = named.prefix(Self.placeLimit).map(content.place).joined(separator: "; ")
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
        case .contentCheckFailed(let report) where report.isOnlyUnreadable: reason = string(.repairFailedUnchecked)
        case .contentCheckFailed(let report):
            let culprit = report.failures.lazy.compactMap(\.culprit).first
            let question = questions.first { $0.changes.contains { $0.id == culprit } }
            reason =
                question.map { string(.repairFailedAfter, .literal(name($0.kind, $0.mode))) }
                ?? string(.repairFailedUnknown)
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
            safeLine: frame.safeLine, notice: notice, primary: frame.primary, back: frame.back, extra: frame.extra,
            mode: mode)
    }

    /// "Now save the copy". `sizes`: from the workbook the person opened, not from the corrected file.
    /// `more`: what is left for the advanced view. "Nothing else to ask" would read as "nothing else to remove" then.
    func ready(sizes: SimpleSizes, more: String? = nil) -> RepairReadyScreen {
        RepairReadyScreen(
            title: string(.repairReadyTitle), sizes: sizes,
            lines: [
                SimpleLine(text: string(.repairNotSaved)), SimpleLine(text: more ?? string(.repairReadyNothingMore)),
            ])
    }

    /// `notice`: a write was cancelled. `isChecking`: the figures or the check are still to come.
    func readyChrome(fileName: String, isChecking: Bool, notice: String? = nil) -> SimpleChromeModel {
        let steps = SimpleStep.repairCases.filter { $0 != .permissions }
        return SimpleChromeModel(
            steps: steps, current: .copy, isDone: false, spokenStep: spoken(.copy, of: steps),
            safeLine: string(.simpleSafe, .literal(TextSafety.line(fileName))),
            notice: isChecking ? string(.optimizeHintChecking) : notice,
            primary: button(.simpleSave, .save, isEnabled: !isChecking), back: button(.simpleBack, .back),
            mode: mode)
    }

    /// The result of 1.1 with what the repair has changed. Its check compared the copy with the corrected workbook, so
    /// what it says about the values gives way to our words; its warnings stay.
    func saved(_ saved: SimpleSaved, input: RepairInput) -> SimpleSaved {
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
        if input.leavesGoogle { lines.append(SimpleLine(text: string(.googleLater))) }
        lines += rest.filter { $0.kind == .plain }
        return SimpleSaved(
            title: string(.repairDoneTitle), fileName: saved.fileName, sizes: saved.sizes, lines: lines,
            // "only packed" would deny the repair
            cleanup: saved.cleanup.flatMap { $0.rows.isEmpty ? nil : $0 },
            details: saved.details, repair: savedPart(input))
    }

    /// The same on the result of both views.
    func savedPart(_ input: RepairInput) -> RepairSavedPart {
        let count = input.questions.reduce(0) { $0 + $1.changes.count }
        let changes = Array(input.questions.lazy.flatMap(\.changes).prefix(RepairList.rowLimit))
        return RepairSavedPart(
            list: list(
                changes, count: count, title: string(.repairDoneChanges, number(count)), canSave: true,
                consequences: input.questions.lazy.flatMap(\.changes).dropFirst(RepairList.rowLimit)
                    .map(\.consequences)),
            notes: notes(input, title: .googleDoneNotes, hasSave: true),
            advice: SimpleDisclosure(
                title: string(.repairDoneStillClosed),
                items: [SimpleItem(id: 0, title: "", text: string(.repairDoneStillClosedText))]))
    }

    // MARK: Pieces

    private func spoken(_ step: SimpleStep, of steps: [SimpleStep]) -> String {
        string(
            .simpleStepSpoken, number((steps.firstIndex(of: step) ?? 0) + 1), number(steps.count),
            .literal(string(step.title(mode))))
    }

    private func button(_ title: UIKey, _ action: SimpleAction, isEnabled: Bool = true) -> SimpleButton {
        SimpleButton(title: string(title), action: action, isEnabled: isEnabled)
    }

    private func number(_ value: Int) -> TextArgument { .integer(Int64(value)) }

    private func string(_ key: UIKey, _ arguments: TextArgument...) -> String {
        localizer.string((mode == .adapt ? Self.google[key] ?? key : key).rawValue, arguments)
    }

    /// What the same place says when all of it is about a workbook of Google Sheets.
    private static let google: [UIKey: UIKey] = [
        .repairTitle: .googleTitle, .repairSection: .googleSection, .repairHint: .googleHint,
        .repairKeep: .googleKeep, .repairStart: .googleStart, .repairLeft: .googleLeft,
        .repairListing: .googleListing, .repairWorking: .googleWorking, .repairCancelled: .googleCancelled,
        .repairNotSaved: .googleNotSaved, .repairCantTitle: .googleCantTitle, .repairCantLead: .googleCantLead,
        .repairCantNext: .googleCantNext, .repairCantNextOurs: .googleCantNext, .repairCantOurs: .googleCantOurs,
        .repairCantTooMany: .googleCantTooMany, .repairDoneFixed: .googleDoneFixed, .repairDoneSame: .googleDoneSame,
        .repairDoneTry: .googleDoneTry, .repairDoneStillClosedText: .googleDoneStillClosedText,
        .repairFailedAfter: .googleFailedAfter, .repairFailedDiskFull: .googleFailedDiskFull,
        .repairFailedList: .googleFailedList, .repairFailedRemains: .googleFailedRemains,
        .repairFailedTemporary: .googleFailedTemporary, .repairFailedUnchecked: .googleFailedUnchecked,
    ]

    // MARK: The words other places take from here

    /// "Adapt for Excel" on the ordinary step "Findings" of a workbook that opens as it is; without a button when it is
    /// the main one of the step.
    func offer(_ offer: ContentModel.Offer, on found: SimpleFoundScreen, isMain: Bool) -> SimpleFoundScreen {
        var found = found
        // "there is no reason to save a copy" is not true here, or not known yet
        if found.isCompact, offer != .impossible { found.lines = [] }
        found.lines.append(SimpleLine(kind: offer == .checking ? .plain : .warning, text: said(offer)))
        if offer == .open, !isMain { found.problemAction = button(.googleStart, .adapt) }
        return found
    }

    func said(_ words: Said) -> String {
        switch words {
        case .cancelled: string(.repairCancelled)
        case .choice: string(.repairTitle)
        case .blocked: string(.repairCantTitle)
        case .notSaved: string(.repairNotSaved)
        case .start: string(.repairStart)
        case .same: string(.repairDoneSame)
        }
    }

    func said(_ offer: ContentModel.Offer) -> String {
        switch offer {
        case .checking: string(.googleChecking)
        case .open: string(.googleAdvOpens)
        case .impossible: string(.googleAdvCannot)
        }
    }

    enum Said { case cancelled, choice, blocked, notSaved, start, same }
}
