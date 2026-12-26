// What the adaptation of a workbook from Google Sheets says about one formula (card GSHEET-002). Nothing here reads or
// writes a workbook: a formula and its saved value come in, an answer goes out.

import XLCore

/// The three questions the owner may still answer otherwise (card GSHEET-002, «Вопросы владельцу»).
struct GooglePolicy: Equatable, Sendable {
    enum Frozen: Sendable { case value, keep }
    enum Differing: Sendable { case formula, value }
    enum TextFormats: Sendable { case report, value }

    /// 1. A formula Google has replaced by its result: make it a plain value, or only show it.
    var frozen = Frozen.value
    /// 2. SORT and UNIQUE, whose answer may differ from that of Google: a live formula with a warning, or the value.
    var differing = Differing.formula
    /// 3. TEXT with format codes another language of Excel does not know: only show it, or the value.
    var textFormats = TextFormats.report
}

/// What a person loses, the mildest first. The scale of ADR-0015 without `alreadyLost`, which does not occur here.
enum GoogleLoss: Int, Comparable, Sendable {
    case none, noticeable, formula, data

    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

/// Why a formula is changed: the rows of the card, by which the consequences are told.
enum GoogleReason: String, CaseIterable, Sendable {
    /// II1, II2, I4: the prefix of a function or of a parameter.
    case prefix
    /// I5: `ROUND(x)`.
    case defaultArgument
    /// I6: `IFERROR(x)`, `IFNA(x)`. The blank cell of Google becomes an empty text.
    case emptyText
    /// I1: the order of texts and blanks may differ.
    case sort
    /// I2: TRUE and FALSE are written as 1 and -1.
    case sortOrder
    /// I3: ranges in braces. A blank cell becomes 0.
    case braces
    /// The result of a stacking function: a blank cell becomes 0.
    case blankCells
    /// II3: `a` and `A` are the same for Excel.
    case unique
    /// II1, TEXTJOIN and CONCAT: a fraction in a text is written the way the language of Excel does it.
    case numbersInText
    /// II4: the text of the formula comes in the language of Excel.
    case formulaText
    /// I7: Excel has no formula for it, or it is not certain which.
    case noEquivalent
    /// III1: another cell of a frozen result, no formula at all.
    case frozenRest
    /// III2: a frozen formula.
    case frozen
    /// III3: an error Google has saved as a text.
    case frozenError
    /// Questions 2 and 3 answered with «the value».
    case byPolicy
}

extension GoogleReason {
    var consequences: Set<ContentConsequence> {
        switch self {
        case .emptyText: [.emptyText]
        case .sort, .sortOrder: [.textOrder, .blankIsZero]
        case .braces, .blankCells: [.blankIsZero]
        case .unique: [.letterCase, .blankIsZero]
        case .numbersInText: [.numbersInText]
        case .formulaText: [.formulaLanguage]
        case .prefix, .defaultArgument, .noEquivalent, .frozenRest, .frozen, .frozenError, .byPolicy: []
        }
    }
}

/// What is left as it is, for the list of places a person has to look at.
enum GoogleNotice: String, CaseIterable, Sendable {
    /// Question 1 answered with «only show».
    case frozenKept
    /// The stand-in does not say what the cell shows, or belongs to a shared or an array formula.
    case unknownFrozen
    /// A parameter that reads as a cell (`x1`) or a function kept in a name: how Excel reads it is not checked.
    case parameters
    /// A function only Google has.
    case googleFunction
    /// Excel has one too, with its arguments in another order.
    case image
    /// A function of Excel the table does not know as one of Google.
    case unknownFunction
    /// The brackets do not match or stand too deep.
    case unreadable
    /// Fewer arguments than Excel wants, or more: an error in Google too.
    case arguments
    /// II5.
    case textFormat

    /// The same for the list on the screen.
    var note: (kind: ContentNote.Kind, reason: ContentNote.Reason) {
        switch self {
        case .frozenKept: (.frozenFormula, .inUse)
        case .unknownFrozen: (.frozenFormula, .unusualForm)
        case .parameters: (.formula, .notChecked)
        case .googleFunction: (.googleFunction, .noEquivalent)
        case .image: (.image, .noEquivalent)
        case .unknownFunction, .arguments: (.googleFunction, .notChecked)
        case .unreadable: (.formula, .unreadable)
        case .textFormat: (.textFormat, .dependsOnLanguage)
        }
    }
}

enum GoogleAnswer: Equatable, Sendable {
    struct Change: Equatable, Sendable {
        enum Result: Equatable, Sendable {
            case formula(String)
            /// The formula goes, the saved value of the cell stays. Of an array formula: in every cell of it.
            case savedValue
            /// The same, and the text becomes the error it spells.
            case savedError(String)
        }

        var result: Result
        var loss: GoogleLoss
        var reasons: Set<GoogleReason>
        var notices: Set<GoogleNotice> = []
        /// Excel does not open the workbook with the formula as it is.
        var closes = false
        /// The new formula has to be an array formula of its one cell, or Excel would calculate something else.
        var isArray = false
        /// Its answer is an array, of which the cell shows the first item: it cannot grow.
        var isWide = false

        /// Of the formula itself, wherever it stands. `fixedArea` is a matter of the cell.
        var consequences: Set<ContentConsequence> {
            reasons.reduce(into: []) { $0.formUnion($1.consequences) }
        }
    }

    case unchanged(Set<GoogleNotice>)
    case change(Change)
    /// Excel does not open the workbook with this formula, and there is neither a formula nor a value to put here.
    case impossible
}

/// The saved value of a cell with a formula: `t` and `v` of the file, a shared string already looked up.
enum GoogleSaved: Equatable, Sendable {
    case number(String)
    case text(String)
    case boolean(Bool)
    case error(String)
}
