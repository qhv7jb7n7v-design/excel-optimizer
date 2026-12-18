import XLModules

// The contents of the three module sections. An `id` is stable within one screen.

public struct ReportCategoryRow: Sendable, Equatable, Identifiable {
    public let id: WeightCategory
    public let name: String
    public let footprint, compressedSize, uncompressedSize: Int64
    public let partCount: Int
    public let share: Double  // of the file, 0...1
    public let footprintText, compressedText, uncompressedText, partCountText, shareText: String
}

public struct ReportPartRow: Sendable, Equatable, Identifiable {
    public let id: String  // the part name as it is
    public let part: String
    public let category: WeightCategory
    public let categoryName: String
    public let footprint, compressedSize, uncompressedSize: Int64
    public let footprintText, compressedText, uncompressedText: String
    public let orphanNote: String?  // set when nothing refers to the part
}

public struct ReportSheetWeightRow: Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String  // the part name when the sheet name can't be read
    public let footprint, uncompressedSize: Int64
    public let footprintText, uncompressedText: String
    public let parts: [String]  // the parts only this sheet leads to
}

public struct ReportWeightMap: Sendable {
    public let categories: [ReportCategoryRow]  // the heaviest first
    public let parts: [ReportPartRow]  // all of them, the heaviest first
    public let sheets: [ReportSheetWeightRow]
    public let unaccountedBytes: Int64
    public let unaccountedLine: String
}

public struct ReportSheetRow: Sendable, Equatable, Identifiable {
    public let id: Int
    public let position: Int?  // tab number from 1
    public let name, kind, visibility, range: String
    public let tableCount, pivotTableCount, chartCount: Int
    public let commentCount: Int?  // notes and threads; nil when unreadable
    public let commentText: String
    public let part: String  // "—" when the sheet has no part
}

public struct ReportExternalLinkRow: Sendable, Equatable, Identifiable {
    public let id: String
    public let part, kind, target, listed: String
}

public struct ReportStructure: Sendable {
    public let notes: [String]  // .xlsb, unknown sheet order
    public let sheets: [ReportSheetRow]  // tab order
    public let names: [ReportFact]
    public let namesNote: String?  // instead of `names` when there is no data
    public let macros: [ReportFact]
    public let externalLinks: [ReportExternalLinkRow]
    public let styles: [ReportFact]
    public let stylesNote: String?
}

public struct ReportImageRow: Sendable, Equatable, Identifiable {
    public let id: String
    public let part, format: String
    public let footprint: Int64
    public let footprintText: String
    public let pixelCount: Int64?  // for sorting
    public let pixels: String
    public let ppi: Double?
    public let ppiText: String
    public let usedIn: [String]
    public let usedInPlaces: [ReportImagePlace]  // the same places, the path apart from the kind
}

public struct ReportImagePlace: Sendable, Equatable {
    public let path, kind: String
}

public struct ReportDuplicateRow: Sendable, Equatable, Identifiable {
    public let id: Int
    public let parts: [String]
    public let redundantFootprint: Int64
    public let redundantText: String
}

public struct ReportExternalImageRow: Sendable, Equatable, Identifiable {
    public let id: Int
    public let source, target: String
    public let kinds: String
}

public struct ReportImages: Sendable {
    public let facts: [ReportFact]  // number, weight, redundant weight
    public let images: [ReportImageRow]  // the heaviest ones
    public let duplicates: [ReportDuplicateRow]
    public let external: [ReportExternalImageRow]
}
