/// A cause that stays, so there is no repair at all: Excel would not open the copy anyway.
public struct ContentLeftover: Sendable, Hashable {
    public enum Reason: String, Codable, Sendable, CaseIterable {
        case notSupported  // the cause is only found, never corrected
        case ambiguous  // more than one way to correct it
        case noSavedValue  // the formula cannot stay, and there is no number to put in its place
        case unknownMention  // the old name stands where we do not correct it
        case unreadable  // the part cannot be read to the end
        case notLinked  // what is said to be gone, or may be it, is in the file, but nothing leads there
    }

    /// As the diagnosis names it: "A-09.badAddress". Not a closed list, unlike the kinds of fixes.
    public let cause: FindingCode
    public let reason: Reason
    public let place: ContentPlace

    public init(cause: FindingCode, reason: Reason, place: ContentPlace) {
        self.cause = cause
        self.reason = reason
        self.place = place
    }
}

/// What stays as it is and is worth a look: Excel opens the workbook with it, but may show something else there. Unlike
/// a leftover it stands in the way of nothing.
public struct ContentNote: Sendable, Hashable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case textFormat  // TEXT with a format code
        case image  // IMAGE
        case googleFunction  // a function Excel may not have
        case frozenFormula  // the stand-in of Google for a formula, with its result
        case formula  // any other
    }

    public enum Reason: String, Codable, Sendable, CaseIterable {
        case dependsOnLanguage  // right in one language of Excel, wrong in another
        case noEquivalent  // Excel has nothing that does the same
        case notChecked  // how Excel reads it is not known to us
        case unusualForm  // not written the way we know
        case inUse  // a macro, a name or another formula may look at the formula itself
        case outsideCells  // in a rule, a data validation or a name; we correct formulas of cells only
        case unreadable  // the formula cannot be read to the end
    }

    public let kind: Kind
    public let reason: Reason
    public let place: ContentPlace
    /// nil: many cells in one note, or the place says enough.
    public let formula: SensitiveText?

    public init(kind: Kind, reason: Reason, place: ContentPlace, formula: SensitiveText? = nil) {
        self.kind = kind
        self.reason = reason
        self.place = place
        self.formula = formula
    }
}

public struct ContentProposal: Sendable {
    /// In the order of the list: by sheet, then by place.
    public let fixes: [ContentFix]
    public let leftovers: [ContentLeftover]
    /// Shown, never asked about: neither `canStart` nor a checkbox depends on them.
    public let notes: [ContentNote]

    public init(fixes: [ContentFix], leftovers: [ContentLeftover] = [], notes: [ContentNote] = []) {
        self.fixes = fixes
        self.leftovers = leftovers
        self.notes = notes
    }

    /// In whose words it is told: a cause to repair weighs more than what Google Sheets left.
    public var mode: ContentMode {
        fixes.contains { $0.kind.mode == .repair }
            || leftovers.contains { !$0.cause.rawValue.hasPrefix("GSHEET-") } ? .repair : .adapt
    }

    public var editCount: Int { fixes.reduce(0) { $0 + $1.edits.count } }
    public var hasTooManyEdits: Bool { editCount > ContentEdit.maximumCount }
    /// There is something to do, and nothing stands in the way before the checkboxes.
    public var canStart: Bool { !fixes.isEmpty && leftovers.isEmpty && !hasTooManyEdits }

    public func consents() throws(ContentError) -> [ContentConsent] { try ContentConsent.group(fixes) }
}

/// What the person typed instead of the suggestions.
public struct ContentAnswers: Sendable, Hashable {
    public var sheetNames: [SheetKey: String]

    public init(sheetNames: [SheetKey: String] = [:]) {
        self.sheetNames = sheetNames
    }
}

/// A module that corrects content. It reads the package and writes nothing.
public protocol ContentFixer: Sendable {
    var id: ModuleID { get }
    var mode: ContentMode { get }
    /// Of the fixes it may propose.
    var modes: Set<ContentMode> { get }
    /// The same package and answers give the same proposal. A site is named once: the module joins two causes of one
    /// place. Throws `CancellationError`, `PartReadError`, or `ContentError.invalidSheetName` for an answer.
    func propose(
        _ package: any ReadOnlyPackage, context: AnalysisContext, answers: ContentAnswers
    ) async throws -> ContentProposal
}

extension ContentFixer {
    public var modes: Set<ContentMode> { [mode] }
}

public enum ContentError: Error, Sendable, Equatable {
    public enum FixProblem: String, Codable, Sendable, CaseIterable {
        case repeatedID
        case lossNotShown  // no checkbox of the kind owns up to such a loss
        case sameSite  // two edits of one place
        case sourceDiffers  // the source has something else at the site
        case unfitOperation  // the operation does not go with the site
        case wrongMode
    }

    case nothingToFix
    /// Causes that stay, known before the first checkbox.
    case notRepairable([ContentLeftover])
    case tooManyEdits(Int)
    case invalidSheetName(SheetKey, SheetNameProblem)
    case consentMissing([ConsentKind])
    /// A signed workbook and the like, as in the optimization.
    case confirmationMissing([WriteConfirmation])
    /// A bug of the module, found before anything is written.
    case invalidFix(FixID, FixProblem)
    /// The list could not be made.
    case proposalFailed(PartName?)
    case contentCheckFailed(ContentL2Report)
    case auditFailed([AuditFailure])
    /// Disk, source, L1: as the optimization says it.
    case execution(ExecutionError)
    case cancelled
}
