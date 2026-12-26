import XLCore
import XLPackage

/// A fix that has no number yet. It holds texts of the workbook: never print it.
struct RepairDraft {
    let kind: FixKind
    let place: ContentPlace
    var alsoAt: [ContentPlace] = []
    var before: SensitiveText?
    var after: SensitiveText?
    let loss: ContentLoss
    var recalculates = false
    var input: ContentInput?
    var mentions: [ContentMention] = []
    var edits: [ContentEdit]
}

/// The list as it grows.
struct RepairFound {
    /// Past this no list is offered, so there is nothing to look for (`ContentEdit.maximumCount`).
    private var editCount = 0
    private(set) var drafts: [RepairDraft] = []
    private(set) var leftovers: [ContentLeftover] = []
    private var known: Set<ContentLeftover> = []

    mutating func add(_ draft: RepairDraft) {
        guard editCount <= ContentEdit.maximumCount else { return }
        editCount += draft.edits.count
        drafts.append(draft)
    }

    mutating func add(_ drafts: [RepairDraft]) {
        for draft in drafts { add(draft) }
    }

    /// Some cell has no formula any more.
    var losesFormula: Bool {
        drafts.contains { $0.edits.contains(where: \.removesFormula) }
    }

    mutating func addToFront(_ draft: RepairDraft) {
        editCount += draft.edits.count
        drafts.insert(draft, at: 0)
    }

    /// Whose `after` is a formula, or one for each sheet: never a value or a text of a cell.
    private static let showFormulas: Set<FixKind> = [
        .argumentCount, .nameSeparator, .nameWithoutSheet, .totalsRow, .validationLostSheet, .validationTable,
    ]

    /// Another repair changes formulas everywhere, also in the texts that are only going to be written, and the list
    /// shows them as they will be.
    mutating func rewriteFormulas(_ better: (String) -> String?) {
        for number in drafts.indices {
            for index in drafts[number].edits.indices {
                let edit = drafts[number].edits[index]
                guard let operation = edit.formulaOperation(better) else { continue }
                drafts[number].edits[index] = ContentEdit(part: edit.part, site: edit.site, operation: operation)
            }
            // also where no edit writes the formula: a table that only says of the cell below it what is there
            if Self.showFormulas.contains(drafts[number].kind), let after = drafts[number].after,
                let text = better(after.value)
            {
                drafts[number].after = SensitiveText(value: text, sensitivity: after.sensitivity)
            }
        }
    }

    /// One line for a cause and a place.
    mutating func leave(_ cause: FindingCode, _ reason: ContentLeftover.Reason, _ places: [ContentPlace]) {
        for place in places {
            let leftover = ContentLeftover(cause: cause, reason: reason, place: place)
            if known.insert(leftover).inserted { leftovers.append(leftover) }
        }
    }

    func proposal() -> ContentProposal {
        var ordinals: [FixKind: Int] = [:]
        let fixes = drafts.map { draft in
            ordinals[draft.kind, default: 0] += 1
            return ContentFix(
                id: FixID(draft.kind, ordinals[draft.kind, default: 1]), place: draft.place, alsoAt: draft.alsoAt,
                before: draft.before, after: draft.after, loss: draft.loss, input: draft.input,
                recalculates: draft.recalculates,
                mentions: draft.mentions, edits: draft.edits)
        }
        return ContentProposal(fixes: fixes, leftovers: leftovers)
    }
}

extension ContentEdit {
    var removesFormula: Bool {
        if case .cell(_, .formula) = site, operation == .remove { true } else { false }
    }

    private static let formulas = Set(FormulaPlaces.texts.map(\.localName))

    /// nil: it writes no formula, or one that stays.
    fileprivate func formulaOperation(_ better: (String) -> String?) -> ContentOperation? {
        switch (site, operation) {
        case (.cell(_, .formula), .setText(let text)): better(text).map { .setText($0) }
        case (.cell(_, .formula), .setFormula(let text)): better(text).map { .setFormula($0) }
        case (.cell(_, .formula), .setArrayFormula(let text)): better(text).map { .setArrayFormula($0) }
        case (.node(let steps), .setText(let text)) where steps.last.map { Self.formulas.contains($0.name) } == true:
            better(text).map { .setText($0) }
        case (_, .insert(let element, let index)) where Self.formulas.contains(element.name.localName):
            better(element.text).flatMap { SmallElement(element.name, element.attributes, text: $0) }
                .map { .insert($0, before: index) }
        default: nil
        }
    }
}

extension SensitiveText {
    static func content(_ text: String) -> SensitiveText { SensitiveText(value: text, sensitivity: .content) }
    static func userName(_ text: String) -> SensitiveText { SensitiveText(value: text, sensitivity: .userName) }
}
