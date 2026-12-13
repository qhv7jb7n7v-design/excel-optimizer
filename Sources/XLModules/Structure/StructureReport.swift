/// What is inside the workbook (techcard A-02). Sheets follow `context.sheets`; every other list is ordered
/// by part name.
public struct WorkbookStructure: AnalyzerReport {
    public static let schemaVersion = 1

    public let isPackageLevelOnly: Bool  // .xlsb
    public let workbookCodeName: Observed<SensitiveText>
    public let sheets: [SheetInfo]
    public let sheetOrderKnown: Bool
    public let styles: Observed<StyleCounts>
    public let definedNames: Observed<DefinedNameCounts>
    public let macros: MacroSummary
    public let pivotCaches: [PivotCacheInfo]
    public let externalLinks: [ExternalLinkInfo]
    public let slicerCacheCount, timelineCacheCount: Int
    public let connectionCount: Observed<Int>
    public let sharedStrings: Observed<SharedStringsHeader>
    public let personCount: Observed<Int>
}

public struct SheetInfo: Codable, Sendable {
    public let index: Int?  // = localSheetId; nil only if the order is unknown
    public let sheetId: Observed<UInt32>
    public let name: Observed<SensitiveText>  // unavailable → the UI shows the part name
    public let kind: SheetKind?  // nil if the relationship is missing or unexpected
    public let state: Observed<SheetState>
    public let part: PartName?
    public let codeName: Observed<SensitiveText>
    public let dimension: Observed<String>  // raw ST_Ref as written
    public let tables: [TableInfo]
    public let pivotTables: [PivotTableInfo]
    public let slicerCount, timelineCount: Observed<Int>  // elements, not parts
    public let chartCount: Int
    public let comments: CommentCounts?  // nil when the sheet has no comment part
}

/// Elements of the collections of `styles.xml`: actual children, not `@count`.
public struct StyleCounts: Codable, Sendable, Equatable {
    public let numFmts, fonts, fills, borders: Int
    public let cellStyleXfs, cellXfs, dxfs: Int
    public let cellStylesBuiltIn, cellStylesCustom: Int
    public let tableStylesCustom: Int
    public let declaredCountMismatches: [String]  // collection names where @count differs
}

public struct DefinedNameCounts: Codable, Sendable, Equatable {
    public internal(set) var total = 0
    public internal(set) var builtIn = 0
    public internal(set) var hidden = 0  // without the built-in ones
    public internal(set) var local = 0
    public internal(set) var textContainsRefError = 0
    public internal(set) var duplicates = 0
}

public struct MacroSummary: Codable, Sendable {
    public let vba: VbaInfo?  // nil when there is no vbaProject relationship
    public let macroSheetCount, dialogSheetCount: Int
    public let hasMacros: Bool
}

public struct VbaInfo: Codable, Sendable {
    public let part: PartName
    public let compressedSize, uncompressedSize: Int64
    public let hasCfbSignature: Bool
    public let isSigned: Bool
}

public struct TableInfo: Codable, Sendable {
    public let part: PartName
    public let name, displayName: Observed<SensitiveText>
    public let ref, tableType: Observed<String>
}

public struct PivotTableInfo: Codable, Sendable {
    public let part: PartName
    public let name: Observed<SensitiveText>
    public let cacheId: Observed<UInt32>
}

public struct PivotCacheInfo: Codable, Sendable {
    public let part: PartName
    public let cacheId: Observed<UInt32>  // from the main part
    public let recordsPart: PartName?
    public let recordCount: Observed<Int>
    public let refreshOnLoad, saveData: Observed<Bool>
    public let sourceType: Observed<String>
    public let usedByPivotTables: Int  // pivot tables that have a relationship to the cache
}

public enum ExternalLinkKind: String, Codable, Sendable { case externalBook, dde, ole }

public struct ExternalLinkInfo: Codable, Sendable {
    public let part: PartName
    public let kind: Observed<ExternalLinkKind>
    public let target: Observed<SensitiveText>  // .address: hashed in any JSON export
    public let listedInWorkbook: Observed<Bool>  // has <externalReference>; unreadable in .xlsb
}

public struct CommentCounts: Codable, Sendable {
    public let legacyComments: Observed<Int>
    public let notes: Observed<Int>  // legacy comments without a thread on the same ref
    public let threads, replies: Observed<Int>
}

public struct SharedStringsHeader: Codable, Sendable {
    public let count, uniqueCount: Observed<Int>  // as declared, not verified
}
