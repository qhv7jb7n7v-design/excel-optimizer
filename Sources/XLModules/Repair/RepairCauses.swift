import XLCore
import XLPackage

extension FixKind {
    /// The findings a fix of this kind answers. No other list says what we can repair: a new kind does not compile
    /// without its cause.
    var causes: [FindingCode] {
        switch self {
        case .missingRuleFormat: [.opening(.missingRuleFormat)]
        case .emptyName: [.opening(.emptyName)]
        case .emptyAnchor: [.opening(.emptyAnchor)]
        case .pivotTypes: [.opening(.pivotTypes)]
        case .emptyList: [.opening(.emptyList)]
        case .nameLostSheet, .badAddress: [.opening(.badAddress)]
        case .frozenPane: [.opening(.frozenPane)]
        case .emptyFilterValue: [.opening(.emptyFilterValue)]
        case .filterOrder: [.opening(.filterOrder)]
        case .totalsRow: [.opening(.totalsRow)]
        case .pivotError: [.opening(.pivotError)]
        case .mergeOverlap: [.opening(.mergeOverlap)]
        case .elementOrder: [.opening(.elementOrder), .opening(.sectionOrder)]
        case .emptyRun: [.opening(.emptyRun)]
        case .emptyRules: [.opening(.emptyRules)]
        case .shapeGroup: [.opening(.shapeGroup)]
        case .validationLostSheet: [.opening(.validationLostSheet)]
        case .nameSeparator: [.opening(.nameSeparator)]
        case .customPartLost, .themeLost, .propertiesLost: [.brokenRelationship]
        case .cellOrder: [.opening(.cellOrder)]
        case .nameLostLink: [.lostLinks]
        case .missingString, .missingStringFormula: [.opening(.lostString)]
        case .numberFormat: [.opening(.numberFormat)]
        case .lostSheetLink: [FindingCode(rawValue: "A-02.sheetPartMissing")]
        case .validationTable: [.opening(.validationTable)]
        case .longHeader: [.opening(.longHeader)]
        case .longFontName: [.opening(.longFontName)]
        case .notNumber, .notNumberFormula: [.opening(.notNumber)]
        case .fontSize: [.opening(.fontSize)]
        case .longSheetName: [.opening(.longSheetName)]
        case .nameWithoutSheet: [.opening(.nameWithoutSheet)]
        case .longText: [.opening(.longText)]
        case .argumentCount: [.opening(.argumentCount)]
        case .emptyHeading: [.opening(.emptyHeading)]
        case .otherHeading: [.opening(.otherHeading)]
        case .cellFont: [.opening(.lostFormatPart)]
        // no cause by itself: it goes with another repair
        case .emptyLinkID: []
        // the repair of Google Sheets is another module
        case .functionPrefix, .missingArgument, .sortOrder, .arrayLiteral, .unsupportedFormula,
            .frozenResult, .frozenFormula, .frozenError:
            []
        }
    }
}

extension RepairFixer {
    private static let causes = Set(FixKind.allCases.flatMap(\.causes))

    /// Whether there is a fix for the cause. Not a promise: one place of it may turn out to be a leftover, which only
    /// the list of fixes knows.
    ///
    /// - Parameter mainPart: of the workbook; a lost theme or custom XML is a relationship of this part.
    public static func mayFix(_ finding: Finding, mainPart: PartName?) -> Bool {
        guard causes.contains(finding.code) else { return false }
        switch finding.code {
        // in cells a lost link stays, in names wrong arguments do (card REPAIR-001)
        case .lostLinks: return finding.message.key.hasSuffix("InNames")
        case .opening(.argumentCount): return !finding.message.key.hasSuffix("InNames")
        case .brokenRelationship:
            guard case .relationship(let source, _)? = finding.subjects.first else { return false }
            return source == mainPart || finding.message.key.hasSuffix("OfProperties")
        default: return true
        }
    }
}

extension FindingCode {
    static let brokenRelationship = FindingCode(rawValue: "A-01.brokenRelationship")
    static func opening(_ rule: OpeningRule) -> FindingCode { .opening(rule.rawValue) }
}
