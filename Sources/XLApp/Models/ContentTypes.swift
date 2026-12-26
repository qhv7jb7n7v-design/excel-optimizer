import XLCore
import XLReport

// The contract of the repair screens (design 7.2): types only. `ContentModel` keeps a `RepairState` and the ticks,
// `ContentQuestions` makes `RepairQuestion`s of them, `ContentPresenter` turns those into screens of ready words, the
// views draw the words and send a `RepairAction`. The steps and the buttons belong to `SimpleChromeModel`.

// MARK: The model (card 01)

/// Where the repair of one workbook is. A repaired one goes on as an ordinary optimization with exact figures.
public enum RepairState: Sendable {
    /// The list of fixes is being made.
    case listing
    /// The checkboxes: also after "Back", a cancel and an error, with the ticks as they were.
    case choosing(ContentProposal)
    /// At least one cause stays, or there are too many places: no checkboxes and no copy.
    case blocked(ContentProposal)
    case working(ContentProposal, RepairProgress)
    case repaired(ContentProposal, ContentReport)
    /// Nothing is made. `.cancelled` never comes here: it leads back to `.choosing`. nil: the list itself failed.
    case failed(ContentProposal?, ContentError)
}

/// What the person has answered so far. Kept while the workbook is open, never between workbooks.
public struct RepairAnswers: Sendable, Equatable {
    public var accepted: Set<ConsentKind> = []
    /// The checkbox of a signed workbook: the repair changes the package as well.
    public var signatureAccepted = false
    /// What is typed, right or wrong; absent: the suggestion.
    public var sheetNames: [SheetKey: String] = [:]

    public init() {}
}

/// One reason of "Problems" why Excel may not open the workbook, in its words.
public struct RepairCause: Sendable, Equatable {
    public let code: FindingCode
    public let text: String
    public let advice: String?

    public init(code: FindingCode, text: String, advice: String?) {
        self.code = code
        self.text = text
        self.advice = advice
    }
}

/// Where the person has to look after "Repair the Workbook" led back to the checkboxes.
public enum RepairAttention: Sendable, Hashable {
    /// The tick was taken off: the checkbox says something else now.
    case question(ConsentKind)
    /// The core did not take the name in this field.
    case name(SheetKey)
}

/// Everything the presenter needs about one moment.
public struct RepairInput: Sendable {
    public let fileName: String
    public let state: RepairState
    public let answers: RepairAnswers
    /// All the causes, the worst first; the first `RepairChoiceScreen.causeLimit` are shown.
    public let causes: [RepairCause]
    /// Of `ContentQuestions`; for `.blocked`, what could be fixed if nothing stood in the way.
    public let questions: [RepairQuestion]
    public let isSigned: Bool
    /// "The repair was stopped. Your ticks are still here."
    public let wasCancelled: Bool
    /// The checkboxes that lost their tick because a new name changed what they say.
    public let revised: Set<ConsentKind>
    public let attention: RepairAttention?
    /// The workbook opens in Excel as it is: the way back is the ordinary optimization, not another workbook.
    public let isOptional: Bool
    /// What the findings promise, until there is a list to tell.
    public let expected: ContentMode

    /// Whose words the screens have: those of Google Sheets only when nothing in the list is a repair.
    public var mode: ContentMode {
        var modes = questions.map(\.mode)
        switch state {
        case .blocked(let proposal): modes += proposal.leftovers.map(\.mode)
        case .failed(_, .notRepairable(let leftovers)): modes += leftovers.map(\.mode)
        default: break
        }
        return modes.isEmpty ? expected : modes.contains(.repair) ? .repair : .adapt
    }

    /// The places to look at that stay as they are.
    public var notes: [ContentNote] {
        switch state {
        case .choosing(let proposal), .working(let proposal, _), .repaired(let proposal, _): proposal.notes
        case .listing, .blocked, .failed: []
        }
    }
    /// Formulas of Google Sheets stay in the copy: Excel opens the workbook with them.
    let leavesGoogle: Bool

    public init(
        fileName: String, state: RepairState, answers: RepairAnswers, causes: [RepairCause],
        questions: [RepairQuestion], isSigned: Bool, wasCancelled: Bool, revised: Set<ConsentKind> = [],
        attention: RepairAttention? = nil, isOptional: Bool = false, expected: ContentMode = .repair,
        leavesGoogle: Bool = false
    ) {
        self.fileName = fileName
        self.state = state
        self.answers = answers
        self.causes = causes
        self.questions = questions
        self.isSigned = isSigned
        self.wasCancelled = wasCancelled
        self.revised = revised
        self.attention = attention
        self.isOptional = isOptional
        self.expected = expected
        self.leavesGoogle = leavesGoogle
    }
}

/// What the screen of the repair can ask for. "Repair the Workbook" is `SimpleAction.next` of the frame, "Cancel" is
/// `.cancelWrite`, "Back" is `.back`: there are no other main actions here.
public enum RepairAction: Sendable, Equatable {
    case accept(ConsentKind, Bool)
    case acceptSignature(Bool)
    case rename(SheetKey, String)
    case saveList
}

// MARK: The questions (card 02)

/// One checkbox without its words: `ContentConsent` with what its text depends on.
public struct RepairQuestion: Sendable, Equatable, Identifiable {
    public let kind: ConsentKind
    /// One for each fix, in the order of the proposal; their number is N of the title.
    public let changes: [RepairChange]
    /// `.sheetName` only.
    public let names: [RepairSheetName]
    public let additions: [RepairAddition]

    public var id: ConsentKind { kind }

    /// `.record` may stand for changes of both modes: then it is a repair with more to say.
    public var mode: ContentMode { changes.contains { $0.id.kind.mode == .repair } ? .repair : .adapt }

    public init(
        kind: ConsentKind, changes: [RepairChange], names: [RepairSheetName] = [], additions: [RepairAddition] = []
    ) {
        self.kind = kind
        self.changes = changes
        self.names = names
        self.additions = additions
    }
}

/// A sentence after the consequence, there only when it is true of this workbook.
public enum RepairAddition: Sendable, Equatable {
    /// Excel will calculate the workbook; not for `.recalculate`, whose own text says so.
    case recalculates
    /// So many places get the new name of a sheet with it: one change of the list may be ten thousand formulas.
    case references(Int)
    /// The texts of formulas change and the workbook has macros.
    case formulaMacros
    /// Of `ContentWording.googleCopy`: functions that older versions of Excel do not have.
    case newExcel
    /// Some of the changes have consequences of their own: `RepairChange.consequences`.
    case places
    /// The old name stays where only its author can correct it. Not for `.documentProperties`: Excel writes them
    /// anew.
    case mention(ContentMention.Kind, oldName: String)

    /// Of the copy as a whole: said once, over all the checkboxes.
    var isOfCopy: Bool {
        switch self {
        case .recalculates, .formulaMacros, .newExcel: true
        case .references, .places, .mention: false
        }
    }
}

public struct RepairChange: Sendable, Equatable, Identifiable {
    public let id: FixID
    public let place: ContentPlace
    /// The other sheets with the same text.
    public let alsoAt: [ContentPlace]
    public let before, after: RepairText
    public let loss: ContentLoss
    /// Of a new sheet name: the other places that get it.
    public let references: Int
    /// `ContentFix.values`: what the first cells show when the formula is gone; empty: `after` says it.
    public let values: [ContentValue]
    /// `ContentFix.consequences`: said at the place, before the tick.
    public let consequences: Set<ContentConsequence>

    public init(
        id: FixID, place: ContentPlace, alsoAt: [ContentPlace] = [], before: RepairText, after: RepairText,
        loss: ContentLoss, references: Int = 0, values: [ContentValue] = [],
        consequences: Set<ContentConsequence> = []
    ) {
        self.id = id
        self.place = place
        self.alsoAt = alsoAt
        self.before = before
        self.after = after
        self.loss = loss
        self.references = references
        self.values = values
        self.consequences = consequences
    }
}

public enum RepairText: Sendable, Equatable {
    /// As it is in the workbook.
    case content(String)
    /// `FixKind.beforeWords` and `afterWords`: there is no text to show.
    case described(UIKey)
    /// A text over the limit of a cell: its length, and all of it behind "Show all of “Before”".
    case long(String)
    /// What stays of it.
    case cut(String)
}

/// The field "New sheet name".
public struct RepairSheetName: Sendable, Equatable, Identifiable {
    public let sheet: SheetKey
    public let oldName: String
    public let typed: String
    /// Of `SheetNameRule`, against the names of the other sheets and what is typed for them.
    public let problem: SheetNameProblem?

    public var id: SheetKey { sheet }

    public init(sheet: SheetKey, oldName: String, typed: String, problem: SheetNameProblem?) {
        self.sheet = sheet
        self.oldName = oldName
        self.typed = typed
        self.problem = problem
    }
}

// MARK: The screens (card 03 makes them, 04–06 draw them)

/// The step "Repair" in all its states.
public enum RepairScreen: Sendable, Equatable {
    /// The list is being made, or the workbook is being corrected.
    case working(RepairWorking)
    case choice(RepairChoiceScreen)
    case cannot(RepairCannotScreen)
    /// "The copy is not saved": why, and that the original is intact.
    case stopped(SimpleStopped)
}

public struct RepairWorking: Sendable, Equatable {
    /// "Fixing and checking…"; said once.
    public let title: String
    public let note: String?
    /// 0...1; nil while it is not known.
    public let fraction: Double?
}

/// The causes and the checkboxes. Why the main button is off stands in `SimpleChromeModel.notice`.
public struct RepairChoiceScreen: Sendable, Equatable {
    /// "Excel may not open this workbook"
    public let title: String
    /// Excel may not open it, or some of it does not work there.
    public let isWarning: Bool
    /// "Causes found: 7. All of them can be fixed in a copy."
    public let lead: String
    public let causes: [SimpleItem]
    /// "More causes: 4…"
    public let moreCauses: String?
    /// "What we will fix"
    public let section: String
    public let hint: String
    /// "What else will change": what is true of the copy as a whole, whatever the checkbox it comes with.
    public let also: RepairAlso?
    /// The signature: `SimpleQuestionRow` as on the step "Permissions", before the rest.
    public let signature: SimpleQuestionRow?
    public let rows: [RepairRow]
    /// "Why the formulas look different": they are shown as in the file.
    public let formulas: SimpleDisclosure?
    /// "What a frozen formula is", when there are any.
    public let about: SimpleDisclosure?
    /// "Look at these yourself": without a checkbox.
    public let notes: RepairNotes?
    /// "Only what you ticked will change…"
    public let footer: String
    /// Takes the focus when the screen comes back.
    public let attention: RepairAttention?

    public static let causeLimit = 3
}

public struct RepairAlso: Sendable, Equatable {
    public let title: String
    public let lines: [String]
}

public struct RepairRow: Sendable, Equatable, Identifiable {
    public let id: ConsentKind
    public let title: String
    /// The consequence: what changes here, and when not to tick. What is true of the whole copy is in
    /// `RepairChoiceScreen.also`, and what is true of a place stands at the place; then this says that it does.
    public let text: String
    public let isOn: Bool
    public let spoken: String
    /// Why the tick is gone.
    public let notice: String?
    public let names: [RepairNameField]
    public let list: RepairList
}

public struct RepairNameField: Sendable, Equatable, Identifiable {
    public let id: SheetKey
    /// "New sheet name"
    public let label: String
    public let text: String
    /// Under the field and, for the first wrong one, over the main button.
    public let error: String?
    /// "New name of the sheet “…”": also says which one.
    public let spoken: String
}

/// What is under a checkbox and on the result: one change is in sight at once, more are behind `title`.
public struct RepairList: Sendable, Equatable {
    /// "Show the changes: 7", or "What was changed: 7" on the result.
    public let title: String
    /// What is shown here is not quite what Excel shows.
    public let hint: String?
    /// At most `rowLimit`.
    public let rows: [RepairListRow]
    /// "More changes: N…"
    public let more: String?
    /// Of the changes that are not in `rows`: the consequences no row has said.
    public let moreConsequences: [String]
    /// "Save the List…", only for a long text, for more than `rowLimit` changes and on the result.
    public let save: RepairSaveButton?

    public static let rowLimit = 50
    public var isInSight: Bool { rows.count == 1 && more == nil }
}

public struct RepairListRow: Sendable, Equatable, Identifiable {
    public let id: FixID
    /// "Sheet “Prices”, B14"
    public let place: String
    /// "More sheets: 2", and those behind it.
    public let others: RepairOtherPlaces?
    /// May have several lines: one for each sheet.
    public let beforeTitle, before, afterTitle, after: String
    /// How many other places change with it.
    public let note: String?
    /// What a person will see otherwise than in Google Sheets.
    public let consequences: [String]
    /// Of "before" and of "after", when the row has only a part of them.
    public let wholes: [RepairWholeText]
    /// One stop of VoiceOver; without the whole texts.
    public let spoken: String
}

public struct RepairOtherPlaces: Sendable, Equatable {
    public let title: String
    public let places: [String]
}

/// A whole text, behind a disclosure of its own.
public struct RepairWholeText: Sendable, Equatable {
    public let title: String
    /// As it is in the workbook: the screen is made anew with every letter typed, so only what is opened is cleaned.
    let content: String

    public var text: String { TextSafety.sanitized(content) }
}

public struct RepairSaveButton: Sendable, Equatable {
    public let title: String
    /// The file will hold sheet names, formulas and texts: next to the button.
    public let warning: String
}

/// The places of a workbook of Google Sheets that nobody changes and the person has to look at.
public struct RepairNotes: Sendable, Equatable {
    public struct Group: Sendable, Equatable, Identifiable {
        public let id: Int
        public let title, text: String
        /// "Sheet “Prices”, B14: =IMAGE(…)", at most `placeLimit`.
        public let places: [String]
        /// "More places: N…"
        public let more: String?
    }

    /// "Look at these yourself: 7"
    public let title: String
    public let lead: String
    public let groups: [Group]
    /// Only when some places are not here and nothing else on the screen saves the list.
    public let save: RepairSaveButton?

    public static let placeLimit = 5
}

/// "We cannot repair this workbook". No main button but "Another Workbook".
public struct RepairCannotScreen: Sendable, Equatable {
    public let title: String
    public let lead: String
    /// One for each cause that stays: what it is with its places, and the advice.
    public let obstacles: [SimpleItem]
    /// "When you have corrected this, open the workbook here again…"
    public let next: String
    /// "We can fix these ourselves: 5"
    public let ours: SimpleDisclosure?
}

/// Step "Copy" before the panel, when there is nothing to ask: "Now save the copy". The step "Permissions" says the
/// same in `SimpleChromeModel`: `safeLine` has the size, `notice` that the copy is not saved yet.
public struct RepairReadyScreen: Sendable, Equatable {
    public let title: String
    public let sizes: SimpleSizes
    public let lines: [SimpleLine]
}

/// What the result of a repaired workbook has besides that of 1.1.
public struct RepairSavedPart: Sendable, Equatable {
    /// "What was changed: 7", all the checkboxes in one list.
    public let list: RepairList
    public let notes: RepairNotes?
    /// "If the copy does not open"
    public let advice: SimpleDisclosure
}

// MARK: Words

extension ConsentKind {
    /// The title of the checkbox and the consequence under it. The title takes the number of changes, except for
    /// `.sheet` and `.theme`.
    public func words(_ mode: ContentMode) -> (title: UIKey, text: UIKey) {
        switch self {
        case .record where mode == .adapt: (.googleQRecordTitle, .googleQRecordText)
        case .record: (.repairQRecordTitle, .repairQRecordText)
        case .lost: (.repairQLostTitle, .repairQLostText)
        case .numberFormat: (.repairQFormatTitle, .repairQFormatText)
        case .sheet: (.repairQSheetTitle, .repairQSheetText)
        case .list: (.repairQListTitle, .repairQListText)
        case .header: (.repairQHeaderTitle, .repairQHeaderText)
        case .fontName: (.repairQFontNameTitle, .repairQFontNameText)
        case .recalculate: (.repairQRecalculateTitle, .repairQRecalculateText)
        case .fontSize: (.repairQFontSizeTitle, .repairQFontSizeText)
        case .notNumber: (.repairQNotNumberTitle, .repairQNotNumberText)
        case .theme: (.repairQThemeTitle, .repairQThemeText)
        case .sheetName: (.repairQSheetNameTitle, .repairQSheetNameText)
        case .localName: (.repairQLocalNameTitle, .repairQLocalNameText)
        case .longText: (.repairQLongTextTitle, .repairQLongTextText)
        case .rounding: (.repairQRoundingTitle, .repairQRoundingText)
        case .address: (.repairQAddressTitle, .repairQAddressText)
        case .heading: (.repairQHeadingTitle, .repairQHeadingText)
        case .headingText: (.repairQHeadingTextTitle, .repairQHeadingTextText)
        case .cellFont: (.repairQCellFontTitle, .repairQCellFontText)
        case .googleDifference: (.googleQDifferenceTitle, .googleQDifferenceText)
        case .formulaRewritten: (.googleQRewrittenTitle, .googleQRewrittenText)
        case .formulaToValue: (.googleQValueTitle, .googleQValueText)
        case .errorValue: (.googleQErrorTitle, .googleQErrorText)
        }
    }
}

extension FixKind {
    /// For a fix whose `before` is nil. nil: the module always gives the text.
    public var beforeWords: UIKey? { places?.before }
    /// For a fix whose `after` is nil.
    public var afterWords: UIKey? { places?.after }

    private var places: (before: UIKey?, after: UIKey?)? {
        switch self {
        case .missingRuleFormat: (.repairWasMissingRuleFormat, .repairWillMissingRuleFormat)
        case .emptyName: (.repairWasEmptyName, .repairWillEmptyName)
        case .emptyAnchor: (.repairWasEmptyAnchor, .repairWillEmptyAnchor)
        case .pivotTypes: (.repairWasPivotTypes, .repairWillPivotTypes)
        case .emptyList: (.repairWasEmptyList, .repairWillEmptyList)
        case .nameLostSheet: (.repairWasNameLostSheet, .repairWillNameLostSheet)
        case .frozenPane: (.repairWasFrozenPane, .repairWillFrozenPane)
        case .emptyFilterValue: (.repairWasEmptyFilterValue, .repairWillEmptyFilterValue)
        case .filterOrder: (.repairWasFilterOrder, .repairWillFilterOrder)
        case .totalsRow: (.repairWasTotalsRow, .repairWillTotalsRow)
        case .pivotError: (.repairWasPivotError, .repairWillPivotError)
        case .mergeOverlap: (.repairWasMergeOverlap, .repairWillMergeOverlap)
        case .elementOrder: (.repairWasElementOrder, .repairWillElementOrder)
        case .emptyRun: (.repairWasEmptyRun, .repairWillEmptyRun)
        case .emptyRules: (.repairWasEmptyRules, .repairWillEmptyRules)
        case .shapeGroup: (.repairWasShapeGroup, .repairWillShapeGroup)
        case .validationLostSheet: (.repairWasValidationLostSheet, .repairWillValidationLostSheet)
        case .nameSeparator: (.repairWasNameSeparator, .repairWillNameSeparator)
        case .customPartLost: (.repairWasCustomPartLost, .repairWillCustomPartLost)
        case .propertiesLost: (.repairWasPropertiesLost, .repairWillPropertiesLost)
        case .emptyLinkID: (.repairWasEmptyLinkID, .repairWillEmptyLinkID)
        case .cellOrder: (.repairWasCellOrder, .repairWillCellOrder)
        case .nameLostLink: (.repairWasNameLostLink, .repairWillNameLostLink)
        case .missingString: (.repairWasMissingString, .repairWillMissingString)
        case .lostSheetLink: (.repairWasLostSheetLink, .repairWillLostSheetLink)
        case .themeLost: (.repairWasThemeLost, .repairWillThemeLost)
        case .notNumberFormula: (.repairWasNotNumberFormula, .repairWillNotNumberFormula)
        case .missingStringFormula: (.repairWasMissingStringFormula, .repairWillMissingStringFormula)
        case .emptyHeading: (.repairWasEmptyHeading, nil)
        case .cellFont: (.repairWasCellFont, .repairWillCellFont)
        case .numberFormat, .validationTable, .longHeader, .longFontName, .fontSize, .notNumber, .longSheetName,
            .nameWithoutSheet, .longText, .argumentCount, .badAddress, .otherHeading:
            nil
        case .frozenResult: (.googleWasFrozenResult, .googleWillFrozenResult)
        // the module says nothing when a group of cells keeps values of its own
        case .functionPrefix, .missingArgument, .sortOrder, .arrayLiteral, .unsupportedFormula, .frozenFormula,
            .frozenError:
            (nil, .googleWillSavedValue)
        }
    }
}

extension SheetNameProblem {
    /// `.tooLong` takes the number of characters.
    public var words: UIKey {
        switch self {
        case .empty: .repairNameEmpty
        case .tooLong: .repairNameLong
        case .forbiddenCharacters: .repairNameCharacters
        case .edgeApostrophe: .repairNameApostrophe
        case .taken: .repairNameTaken
        }
    }
}

extension ContentLoss {
    public var words: UIKey {
        switch self {
        case .none: .repairLossNone
        case .alreadyLost: .repairLossAlreadyLost
        case .noticeable: .repairLossNoticeable
        case .formula: .repairLossFormula
        case .data: .repairLossData
        }
    }
}

extension ContentMention.Kind {
    /// Takes the old name. nil: nothing to say, Excel writes that place anew.
    public var words: UIKey? {
        switch self {
        case .formulaText: .repairQMentionFormulas
        case .macro: .repairQMentionMacros
        case .query: .repairQMentionQueries
        case .connection: .repairQMentionConnections
        case .documentProperties: nil
        }
    }
}

extension ContentPlace {
    fileprivate var isOfCells: Bool { if case .cells = self { true } else { false } }
}

extension ContentLeftover {
    /// The module that has left it is known by the code of the cause.
    var mode: ContentMode { cause.rawValue.hasPrefix("GSHEET-") ? .adapt : .repair }

    /// The title and the advice on the screen "We cannot repair this workbook". A nil title: the words of the finding
    /// `cause`, and after `advice` those of `problem.<cause>.advice`.
    public var words: (title: UIKey?, advice: UIKey) {
        switch (cause.rawValue, reason) {
        case (_, .noSavedValue) where mode == .adapt: (.googleCantNoValueTitle, .googleCantNoValueAdvice)
        // the sheet is read, a group of its formulas is not understood
        case (_, .unreadable) where mode == .adapt && place.isOfCells: (.googleCantCellsTitle, .googleCantCellsAdvice)
        case (_, .unreadable) where mode == .adapt: (.googleCantSheetTitle, .googleCantSheetAdvice)
        case _ where mode == .adapt: (.googleCantOutsideTitle, .googleCantOutsideAdvice)
        case ("A-09.lostString", .notLinked): (.repairCantNotLinkedTexts, .repairCantNotLinkedAdvice)
        case (_, .notLinked): (.repairCantNotLinkedTitle, .repairCantNotLinkedAdvice)
        case ("A-09.calcChain", .ambiguous): (.repairCantChainUnknownTitle, .repairCantChainUnknownAdvice)
        case ("A-09.lostCellFormat", _): (.repairCantCellFormatTitle, .repairCantCellFormatAdvice)
        case ("A-09.calcChain", _): (.repairCantCalcChainTitle, .repairCantCalcChainAdvice)
        case ("A-09.tableName", _): (.repairCantTableNameTitle, .repairCantTableNameAdvice)
        case ("A-09.sharedFormula", _): (.repairCantSharedFormulaTitle, .repairCantSharedFormulaAdvice)
        case ("A-09.missingArgument", _): (.repairCantMissingArgumentTitle, .repairCantMissingArgumentAdvice)
        case ("A-09.badAddress", .noSavedValue): (.repairCantAddressTitle, .repairCantAddressAdvice)
        case ("A-09.longSheetName", .unknownMention): (.repairCantSheetNameTitle, .repairCantSheetNameAdvice)
        case ("A-02.duplicateSheetName", _): (.repairCantSameSheetsTitle, .repairCantSameSheetsAdvice)
        case ("A-01.brokenRelationship", .ambiguous): (.repairCantLinksTitle, .repairCantLinksAdvice)
        case ("A-09.cellAddress", _): (.repairCantCellAddressTitle, .repairCantCellAddressAdvice)
        case ("A-09.damagedPart", _), (_, .unreadable): (.repairCantDamagedTitle, .repairCantDamagedAdvice)
        case (_, .ambiguous), (_, .unknownMention): (nil, .repairCantAmbiguousAdvice)
        case (_, .notSupported), (_, .noSavedValue): (nil, .repairCantNotSupportedAdvice)
        }
    }
}
