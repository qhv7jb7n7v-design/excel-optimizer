/// What is inside the file. Rights are derived separately (FormatPolicy).
public enum ContainerVerdict: String, Codable, Sendable {
    case spreadsheet  // OPC package with a known SpreadsheetML / XLSB main part
    case encrypted, legacyXls, notSpreadsheet, corrupted, unsupported
}

public enum SpreadsheetKind: String, Codable, Sendable { case xlsx, xlsm, xltx, xltm, xlam, xlsb }

public struct FormatInfo: Codable, Sendable {
    public let verdict: ContainerVerdict
    public let kind: SpreadsheetKind?  // nil unless verdict == .spreadsheet
    public let mainPart: PartName?  // from /_rels/.rels, never hardcoded
    public let conformance: Conformance?  // by the officeDocument relationship type
    public let isSigned: Bool
    public let isZip64: Bool
    public let extensionMatchesContent: Bool
    public let diagnostics: [DiagnosticEntry]  // sorted array, not a dictionary (О-7)

    public init(
        verdict: ContainerVerdict, kind: SpreadsheetKind? = nil, mainPart: PartName? = nil,
        conformance: Conformance? = nil, isSigned: Bool = false, isZip64: Bool = false,
        extensionMatchesContent: Bool = true, diagnostics: [DiagnosticEntry] = []
    ) {
        self.verdict = verdict
        self.kind = kind
        self.mainPart = mainPart
        self.conformance = conformance
        self.isSigned = isSigned
        self.isZip64 = isZip64
        self.extensionMatchesContent = extensionMatchesContent
        self.diagnostics = diagnostics
    }
}

public struct DiagnosticEntry: Codable, Sendable, Hashable {
    public let key, value: String

    public init(key: String, value: String) {
        self.key = key
        self.value = value
    }
}

public enum WriteScope: String, Codable, Sendable { case none, packageOnly, full }

public enum WriteBlocker: String, Codable, Sendable, CaseIterable {
    case extensionMismatch  // F-01 §9
    case addIn  // .xlam: names and macros are used by other workbooks
    case backslashNames  // APPNOTE 4.4.17.1 violated
    case spaceInSheetPartName  // "xl/worksheets/sheet 1.xml": Excel does not open such a workbook (O-7)
    case unaccountedBytes  // Excel opens only via repair (A-01, question 1)
    case localHeaderMismatch  // a reader of local headers would see another archive
    case crcMismatchInSource  // ADR-0001: raw copy would carry the damage silently
    case partWithoutContentType  // PKG-001, П-1: Excel opens such a book only via repair (not a trash item)
    case brokenRelationship  // PKG-001, П-1: an internal relationship to a part that is not there
    case unreadableRelationships  // design 2.2, Р-3: a `.rels` part that cannot be read
    case nonStandardEncoding  // ADR-0009: an XML part not in UTF-8 or UTF-16
}

public enum WriteConfirmation: String, Codable, Sendable, CaseIterable, Comparable {
    case signedPackage  // the signature of the copy becomes invalid (П-4)
    case iterativeCalculation  // PKG-003: iterations on or unknown, recalculation order may matter
    case printerSettingsReset  // META-001: print settings of the sheets return to defaults
    case usedRangeChange  // RANGE-001, RANGE-002, STYLE-002 in a book with macros: the used range may get smaller
    case futureInputFormat  // RANGE-002: new input below or to the right of the data loses the line style
    case blankSheetFormats  // RANGE-001.noData: a sheet without data loses the formats set in advance
    case conditionalFormatMerge  // RANGE-003: conditional formatting rules are merged
    case definedNameRemoval  // NAME-001: unused names go; other workbooks and documents are not searched
    case plainNameRemoval  // NAME-001, ordinary and hidden names: they may have been made for use outside
    case externalLinkRemoval  // LINK-001: unused links and the saved data of their workbooks go
    case macrosMayUseStyleNames  // STYLE-003 in a book with macros: a macro may call a removed style by its name
    case namedStyleMerge  // STYLE-002: cells on equal styles get one style, and an edit of it changes them all

    /// By raw value: plans and reports list confirmations in one stable order.
    public static func < (lhs: WriteConfirmation, rhs: WriteConfirmation) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public struct FormatPolicy: Codable, Sendable {
    public let canAnalyze: Bool
    public let writeScope: WriteScope  // by kind: xlsb → packageOnly, rejected → none
    public let writeBlockers: [WriteBlocker]  // non-empty → no write at all
    public let writeConfirmations: [WriteConfirmation]
    private let rejection: ContainerVerdict?

    public init(
        verdict: ContainerVerdict, canAnalyze: Bool, writeScope: WriteScope,
        writeBlockers: [WriteBlocker] = [], writeConfirmations: [WriteConfirmation] = []
    ) {
        self.canAnalyze = canAnalyze
        self.writeScope = writeScope
        self.writeBlockers = writeBlockers
        self.writeConfirmations = writeConfirmations
        rejection = verdict == .spreadsheet ? nil : verdict
    }

    /// The single-word verdict of F-01 §13 for UI, CLI exit codes and the corpus manifest.
    public var displayVerdict: DisplayVerdict {
        switch rejection {
        case .encrypted: return .encrypted
        case .legacyXls: return .legacyXls
        case .notSpreadsheet: return .notSpreadsheet
        case .corrupted: return .corrupted
        case .unsupported: return .unsupported
        case .spreadsheet, nil: break
        }
        if !writeBlockers.isEmpty { return .analysisOnly }
        switch writeScope {
        case .full: return .supported
        case .packageOnly: return .packageOnly
        case .none: return .analysisOnly
        }
    }
}

public enum DisplayVerdict: String, Codable, Sendable {
    case supported, packageOnly, analysisOnly
    case encrypted, legacyXls, notSpreadsheet, corrupted, unsupported
}
