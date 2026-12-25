import XLCore
import XLPackage

/// A fix that has no number yet. It holds texts of the workbook: never print it.
struct RepairDraft {
    let kind: FixKind
    let place: ContentPlace
    var before: SensitiveText?
    var after: SensitiveText?
    let loss: ContentLoss
    var recalculates = false
    var edits: [ContentEdit]
}

/// The list as it grows.
struct RepairFound {
    /// Past this no list is offered, so there is nothing to look for (`ContentEdit.maximumCount`).
    private var editCount = 0
    private(set) var fixes: [ContentFix] = []
    private(set) var leftovers: [ContentLeftover] = []
    private var ordinals: [FixKind: Int] = [:]
    private var known: Set<ContentLeftover> = []

    mutating func add(_ draft: RepairDraft) {
        guard editCount <= ContentEdit.maximumCount else { return }
        editCount += draft.edits.count
        let ordinal = ordinals[draft.kind, default: 0] + 1
        ordinals[draft.kind] = ordinal
        fixes.append(
            ContentFix(
                id: FixID(draft.kind, ordinal), place: draft.place, before: draft.before, after: draft.after,
                loss: draft.loss, recalculates: draft.recalculates, edits: draft.edits))
    }

    mutating func add(_ drafts: [RepairDraft]) {
        for draft in drafts { add(draft) }
    }

    /// One line for a cause and a place.
    mutating func leave(_ cause: FindingCode, _ reason: ContentLeftover.Reason, _ places: [ContentPlace]) {
        for place in places {
            let leftover = ContentLeftover(cause: cause, reason: reason, place: place)
            if known.insert(leftover).inserted { leftovers.append(leftover) }
        }
    }

    func proposal() -> ContentProposal { ContentProposal(fixes: fixes, leftovers: leftovers) }
}

extension SensitiveText {
    static func content(_ text: String) -> SensitiveText { SensitiveText(value: text, sensitivity: .content) }
    static func userName(_ text: String) -> SensitiveText { SensitiveText(value: text, sensitivity: .userName) }
}
