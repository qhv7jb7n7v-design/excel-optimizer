/// One checkbox: a consequence, not a cause. Declared in the order of the screen. The raw value is the word of
/// `xlopt repair --accept`.
public enum ConsentKind: String, Codable, Sendable, CaseIterable, Comparable {
    case record  // nothing is lost
    case lost  // gone before us
    case numberFormat = "format"
    case sheet
    case list
    case header
    case fontName = "font-name"
    case recalculate
    case fontSize = "font-size"
    case notNumber = "not-number"
    case theme
    case sheetName = "sheet-name"
    case localName = "local-name"
    case longText = "long-text"
    case rounding
    case address
    case heading
    case headingText = "heading-text"
    case cellFont = "font"
    // Google Sheets
    case googleDifference = "google-difference"
    case formulaRewritten = "formula-rewritten"
    case formulaToValue = "formula-to-value"
    case errorValue = "error-value"

    /// The most that the words of the checkbox own up to.
    public var heaviestLoss: ContentLoss {
        switch self {
        case .record, .recalculate: .none
        case .lost, .theme: .alreadyLost
        case .numberFormat, .sheet, .list, .fontName, .fontSize, .sheetName, .localName, .heading, .headingText,
            .cellFont, .googleDifference:
            .noticeable
        case .rounding, .address, .formulaRewritten, .formulaToValue: .formula
        case .header, .notNumber, .longText, .errorValue: .data
        }
    }

    public static func < (lhs: ConsentKind, rhs: ConsentKind) -> Bool { lhs.order < rhs.order }

    private var order: Int { Self.allCases.firstIndex(of: self) ?? Self.allCases.count }
}

/// A checkbox and the fixes it stands for. None is ticked beforehand and all are needed: a cause left in place would
/// keep Excel from opening the copy.
public struct ContentConsent: Sendable, Hashable, Identifiable {
    public let kind: ConsentKind
    /// In the order of the proposal; never empty.
    public let fixes: [FixID]
    /// The heaviest among the fixes.
    public let loss: ContentLoss
    /// Excel will calculate the whole workbook when it opens the copy.
    public let recalculates: Bool

    public var id: ConsentKind { kind }

    /// Every fix under exactly one checkbox, the checkboxes in the order of the screen. Throws for a fix whose loss
    /// no checkbox owns up to, and for two fixes of one id: such a proposal is a bug of its module.
    public static func group(_ fixes: [ContentFix]) throws(ContentError) -> [ContentConsent] {
        var groups: [ConsentKind: [ContentFix]] = [:]
        var seen: Set<FixID> = []
        for fix in fixes {
            guard seen.insert(fix.id).inserted else { throw .invalidFix(fix.id, .repeatedID) }
            guard let kind = fix.kind.consent(for: fix.loss) else { throw .invalidFix(fix.id, .lossNotShown) }
            groups[kind, default: []].append(fix)
        }
        return groups.sorted { $0.key < $1.key }.map { kind, fixes in
            ContentConsent(
                kind: kind, fixes: fixes.map(\.id), loss: fixes.map(\.loss).max() ?? .none,
                recalculates: fixes.contains(where: \.recalculates))
        }
    }
}
