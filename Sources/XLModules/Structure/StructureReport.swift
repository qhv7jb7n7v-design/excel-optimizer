/// The model of techcard A-02; its fields come with the analyzer (design 1.6, wave 2).
public struct WorkbookStructure: AnalyzerReport {
    public static let schemaVersion = 1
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
