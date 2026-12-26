/// What stands behind the button: repairing a workbook that Excel does not open, or adapting one of Google Sheets.
public enum ContentMode: String, Codable, Sendable, CaseIterable {
    case repair, adapt
}

/// What the person loses, from the mildest (ADR-0015 §1). L2 works it out again and refuses a copy that loses more
/// than was shown.
public enum ContentLoss: Int, Codable, Sendable, CaseIterable, Comparable {
    /// The data, the formulas and the look are as before.
    case none
    /// Gone before us, only the trace of it is taken away.
    case alreadyLost
    /// The person will see it: the look, a caption, a name.
    case noticeable
    /// Another formula, or a value instead of one.
    case formula
    /// A value changed or cut.
    case data

    /// The last two are HIGH: nothing chooses them but the person (НФТ-5).
    public var risk: RiskLevel { self >= .formula ? .high : .medium }

    public static func < (lhs: ContentLoss, rhs: ContentLoss) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// What is corrected. A closed list: a new kind needs words of its own and a rule of L2. The number is the rule of
/// A-09 and REPAIR-001, or the row of GSHEET-002.
public enum FixKind: String, Codable, Sendable, CaseIterable {
    // Repair. The person decides nothing here but whether to agree.
    case missingRuleFormat  // 1
    case emptyName  // 2
    case emptyAnchor  // 5
    case pivotTypes  // 6
    case emptyList  // 7
    case nameLostSheet  // 15, in a defined name
    case frozenPane  // 16
    case emptyFilterValue  // 18
    case filterOrder  // 19
    case totalsRow  // 20
    case pivotError  // 21
    case mergeOverlap  // 22
    case elementOrder  // 23, 25, K3
    case emptyRun  // 24
    case emptyRules  // 26
    case shapeGroup  // 27
    case validationLostSheet  // 29
    case nameSeparator  // 30
    case customPartLost  // 32, custom XML
    case propertiesLost  // 32, `docProps`
    case cellOrder  // 35
    case nameLostLink  // 37
    case missingString  // K1, no formula
    // Repair, each with a consequence of its own.
    case numberFormat  // 3
    case lostSheetLink  // 33
    case emptyLinkID  // 33, any other relationship without an id of its own; nothing refers to it
    case validationTable  // 17
    case longHeader  // 11
    case longFontName  // 9
    case notNumberFormula  // 4, the cell has a formula
    case missingStringFormula  // K1, the cell has a formula
    case fontSize  // 10
    case notNumber  // 4, no formula
    case themeLost  // 32, the theme
    case longSheetName  // 8
    case nameWithoutSheet  // 13
    case longText  // 12
    case argumentCount  // 14
    case badAddress  // 15, in a cell
    case emptyHeading  // K2, the heading is empty
    case otherHeading  // K2, the heading holds something else
    case cellFont  // K4
    // Adaptation of Google Sheets.
    case functionPrefix  // I1, I4, II1–II4
    case missingArgument  // I5, I6
    case sortOrder  // I2
    case arrayLiteral  // I3
    case unsupportedFormula  // I7
    case frozenResult  // III1
    case frozenFormula  // III2
    case frozenError  // III3

    public var mode: ContentMode {
        switch self {
        case .functionPrefix, .missingArgument, .sortOrder, .arrayLiteral, .unsupportedFormula, .frozenResult,
            .frozenFormula, .frozenError:
            .adapt
        default: .repair
        }
    }

    /// The checkbox a fix of this kind and loss stands under. nil: the loss is heavier than any checkbox of the kind
    /// says, so the fix must not be offered.
    public func consent(for loss: ContentLoss) -> ConsentKind? {
        let consent: ConsentKind
        switch self {
        case .numberFormat: consent = .numberFormat
        case .lostSheetLink: consent = .sheet
        case .validationTable: consent = .list
        case .longHeader: consent = .header
        case .longFontName: consent = .fontName
        case .notNumberFormula, .missingStringFormula: consent = .recalculate
        case .fontSize: consent = .fontSize
        case .notNumber: consent = .notNumber
        case .themeLost: consent = .theme
        case .longSheetName: consent = .sheetName
        case .nameWithoutSheet: consent = .localName
        case .longText: consent = .longText
        case .argumentCount: consent = .rounding
        case .badAddress: consent = .address
        case .emptyHeading: consent = .heading
        case .otherHeading: consent = .headingText
        case .cellFont: consent = .cellFont
        case .sortOrder, .arrayLiteral: consent = .formulaRewritten
        case .unsupportedFormula, .frozenFormula: consent = .formulaToValue
        case .frozenError: consent = .errorValue
        case .functionPrefix, .missingArgument:
            switch loss {
            case .none, .alreadyLost: consent = .record
            case .noticeable: consent = .googleDifference
            case .formula, .data: consent = .formulaRewritten
            }
        case .missingRuleFormat, .emptyName, .emptyAnchor, .pivotTypes, .emptyList, .nameLostSheet, .frozenPane,
            .emptyFilterValue, .filterOrder, .totalsRow, .pivotError, .mergeOverlap, .elementOrder, .emptyRun,
            .emptyRules, .shapeGroup, .validationLostSheet, .nameSeparator, .customPartLost, .propertiesLost,
            .emptyLinkID, .cellOrder, .nameLostLink, .missingString, .frozenResult:
            consent = loss == .none ? .record : .lost
        }
        return loss <= consent.heaviestLoss ? consent : nil
    }
}
