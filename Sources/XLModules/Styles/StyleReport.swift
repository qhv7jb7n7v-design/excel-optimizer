// The report of A-04 (card A-04, 2.1 and the model of its result): counts and sizes. The only names of the workbook in
// it are five examples of unused styles, marked for redaction.

import XLCore

/// The sections of `styles.xml` that are weighed; `other` is what is left of the part.
public enum StyleSection: String, Codable, Sendable, CaseIterable {
    case cellStyleXfs, cellStyles, cellXfs, dxfs, fonts, fills, borders, numFmts, tableStyles, extLst, other
}

public struct StyleSectionWeight: Codable, Sendable, Equatable {
    public let section: StyleSection
    /// Before compression.
    public let bytes: Int
}

public struct DxfReferenceCount: Codable, Sendable, Equatable {
    /// `cfRule`, `filter`, `table`, `pivotFormat`, `tableStyle`, `slicerStyle` or `timelineStyle`.
    public let kind: String
    public let count: Int
}

/// Why the counts are missing.
public enum StyleUnavailable: String, Codable, Sendable {
    case noStyleSheet, unsupportedEncoding, partTooLarge, unreadablePart, binaryWorkbook
}

public struct StylePartWeight: Codable, Sendable {
    public let name: PartName
    public let compressedSize, uncompressedSize: Int64
    /// The compressed size over the size of the file.
    public let share: Double
}

/// One list of `styles.xml`. `unused` is nil when it cannot be told.
public struct StyleListStats: Codable, Sendable, Equatable {
    public let total: Int
    public let unused: Int?
    public let duplicates: Int
}

public struct NamedStyleStats: Codable, Sendable {
    public let total, builtin, custom: Int
    /// Custom names no cell format leads to and no table holds; nil when it cannot be told.
    public let unused, heldByTables: Int?
    public let duplicateGroups, duplicateExtra: Int
    /// Names STYLE-002 would take after STYLE-003.
    public let mergeable: Int?
    /// The first five unused names.
    public let sampleNames: [SensitiveText]
}

public struct DxfStats: Codable, Sendable {
    public let total: Int
    public let unused: Int?
    public let distinct, duplicates: Int
    /// In the order of the kinds, those that occur only.
    public let references: [DxfReferenceCount]
    public let outOfRange, unknownReferences: Int
}

public struct StyleReport: AnalyzerReport {
    public static let schemaVersion = 1

    /// From this many named styles saving in Excel takes at least half a second longer: about 0.17 s for every
    /// thousand (card A-04, "Быстродействие").
    public static let slowSavingStyles = 3_000

    public var part: StylePartWeight?
    /// In the order of `StyleSection`, those that are there only.
    public var sections: [StyleSectionWeight] = []
    public var cellFormats: StyleListStats?
    public var namedStyles: NamedStyleStats?
    public var samples: StyleListStats?
    public var fonts: StyleListStats?
    public var fills: StyleListStats?
    public var borders: StyleListStats?
    public var numberFormats: StyleListStats?
    public var dxfs: DxfStats?
    public var tableStyles: Int?
    public var slicerStyles: Int?
    public var unavailable: StyleUnavailable?

    public var slowsSaving: Bool { (namedStyles?.total ?? 0) >= Self.slowSavingStyles }

    public init() {}
}
