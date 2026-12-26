/// The kind and the number of the fix among its kind, from 1. The same file and answers give the same ids.
public struct FixID: Codable, Sendable, Hashable, Comparable {
    public let kind: FixKind
    public let ordinal: Int

    public init(_ kind: FixKind, _ ordinal: Int) {
        self.kind = kind
        self.ordinal = ordinal
    }

    public static func < (lhs: FixID, rhs: FixID) -> Bool {
        (lhs.kind.rawValue, lhs.ordinal) < (rhs.kind.rawValue, rhs.ordinal)
    }
}

/// Where a person looks for it.
public enum ContentPlace: Sendable, Hashable {
    /// `count` cells inside `range`: a shared group is one place.
    case cells(sheet: SheetKey, name: SensitiveText, range: CellArea, count: Int)
    case sheet(SheetKey, name: SensitiveText)
    case name(SensitiveText)
    case table(SensitiveText)
    case pivotTable(SensitiveText)
    case part(PartName)
    case workbook
}

/// A place that still says the old name, because only its author can correct it. L2 lets the old name stay in these
/// parts only.
public struct ContentMention: Sendable, Hashable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case formulaText  // INDIRECT("'Old'!A1")
        case macro
        case query  // Power Query
        case connection
        case documentProperties  // docProps/app.xml; Excel writes the list of sheets anew
    }

    public let kind: Kind
    public let part: PartName
    public let count: Int

    public init(kind: Kind, part: PartName, count: Int) {
        self.kind = kind
        self.part = part
        self.count = count
    }
}

/// What the person may change in a fix.
public indirect enum ContentInput: Sendable, Hashable {
    /// `taken`: the names of the other sheets.
    case sheetName(sheet: SheetKey, suggested: String, taken: [String])
}

/// What a person will see otherwise than in Google Sheets because of a new formula, whatever the kind of the fix: one
/// formula may be changed in several ways, and its kind tells only one of them. That a value stands in place of the
/// formula is said by the kind itself. L2 works them out again and refuses a fix that keeps one back.
public enum ContentConsequence: String, Codable, Sendable, CaseIterable {
    case emptyText  // `,""` is added: an empty text where Google shows a blank cell, `+1` with it is an error
    case blankIsZero  // a blank cell of the source comes out as 0
    case textOrder  // texts and blanks may be sorted in another order
    case letterCase  // `a` and `A` are one value of a list without duplicates
    case numbersInText  // 25,5 instead of 25.5, by the settings of Excel
    case formulaLanguage  // the text of a formula in the language of Excel
    case fixedArea  // the result fills the cells it fills now and does not grow with the data
}

/// What a cell holds when its formula is gone, as the file has it: a date is its number.
public enum ContentValue: Sendable, Hashable {
    case number(String)
    case text(SensitiveText)
    case boolean(Bool)
    case error(String)
}

/// One row of the list of changes.
public struct ContentFix: Sendable, Hashable, Identifiable {
    public let id: FixID
    public let place: ContentPlace
    /// Where else the same correction shows: one text of the list of strings may stand on several sheets. The counts of
    /// `place` and of these together are all its cells.
    public let alsoAt: [ContentPlace]
    /// `.content`, or `.userName` for a name. nil: there is no text to show, the kind says it all.
    public let before, after: SensitiveText?
    public let loss: ContentLoss
    public let input: ContentInput?
    /// The value of a formula is taken away, so Excel has to calculate when it opens the copy. The core asks it to.
    public let recalculates: Bool
    public let mentions: [ContentMention]
    public let consequences: Set<ContentConsequence>
    /// Of a fix of GSHEET-002 that puts values in place of formulas: those of the first cells, row by row, at most
    /// `shownValues`. Empty: the kind says it all (`frozenResult`), or a value is not at hand.
    public let values: [ContentValue]
    public static let shownValues = 5
    /// All of them or none.
    public let edits: [ContentEdit]

    public var kind: FixKind { id.kind }

    public init(
        id: FixID, place: ContentPlace, alsoAt: [ContentPlace] = [], before: SensitiveText? = nil,
        after: SensitiveText? = nil, loss: ContentLoss, input: ContentInput? = nil, recalculates: Bool = false,
        mentions: [ContentMention] = [], consequences: Set<ContentConsequence> = [], values: [ContentValue] = [],
        edits: [ContentEdit]
    ) {
        self.id = id
        self.place = place
        self.alsoAt = alsoAt
        self.before = before
        self.after = after
        self.loss = loss
        self.input = input
        self.recalculates = recalculates
        self.mentions = mentions
        self.consequences = consequences
        self.values = values
        self.edits = edits
    }
}
