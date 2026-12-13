/// The model of techcard A-03.
public struct ImagesReport: AnalyzerReport {
    public static let schemaVersion = 1
    public let images: [ImageInfo]  // sorted by PartName
    public let externalImages: [ExternalImageRef]  // target stored as-is, never fetched
    public let duplicateGroups: [DuplicateGroup]

    public init(
        images: [ImageInfo] = [], externalImages: [ExternalImageRef] = [], duplicateGroups: [DuplicateGroup] = []
    ) {
        self.images = images
        self.externalImages = externalImages
        self.duplicateGroups = duplicateGroups
    }
}

public enum ImageFormat: String, Codable, Sendable {
    case png, jpeg, gif, bmp, tiff, emf, wmf, emz, wmz, svg, jpegXR, unknown
}

public enum ImageUsageKind: String, Codable, Sendable {
    case picture, shapeFill, chartFill, sheetBackground, headerFooter, vmlShape
    case olePreview, svgPrimary, svgFallback, hdPhotoLayer, inCellPicture, thumbnail, other
}

public struct PixelSize: Codable, Sendable, Hashable {
    public let width, height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

public struct SizeMM: Codable, Sendable, Hashable {
    public let width, height: Fixed1
}

/// Informational only: the size on the sheet is set by the anchor, not by the file.
public struct DPI: Codable, Sendable, Hashable {
    public let x, y: Fixed1
}

public struct SizeEMU: Codable, Sendable, Hashable {
    public let cx, cy: Int64
}

/// `a:srcRect` in 1/100 000 of the picture.
public struct CropRect: Codable, Sendable, Hashable {
    public let l, t, r, b: Int
}

public enum DisplaySizeSource: String, Codable, Sendable {
    case shapeTransform, anchorExtent, unknown
}

public struct ImageInfo: Codable, Sendable {
    public let part: PartName
    public let contentType: String?
    public let formatBySignature: ImageFormat
    public let formatByContentType: ImageFormat?
    public let compressedSize, uncompressedSize, footprint: Int64  // context.index
    public let sha256: Observed<String>  // over limit → unavailable(.limitExceeded)
    public let pixelSize: Observed<PixelSize>  // vector → absent; unreadable → unavailable(.malformed)
    public let vectorFrameMM: Observed<SizeMM>  // EMF/WMF in 0.1 → unavailable(.notInThisVersion)
    public let dpi: DPI?  // nil = not in the file
    public let owner: PartOwner  // context.ownership.owner(of:); in-cell → .workbook
    public let isOrphan: Bool  // == (owner == .unreachable)
    public internal(set) var sameBytesAs: PartName?
    public internal(set) var usages: [ImageUsage]
    public internal(set) var effectivePPI: Observed<Fixed1>  // largest usage, min over axes
}

public struct ImageUsage: Codable, Sendable {
    public let kind: ImageUsageKind
    public let sourcePart: PartName
    public let relationshipId: String
    public let displaySizeEMU: SizeEMU?
    public let sizeSource: DisplaySizeSource
    public let cropPer100k: CropRect?
    public let countedByRelationshipOnly: Bool  // binary (.xlsb) or unparsed VML source
}

public struct ExternalImageRef: Codable, Sendable {
    public let sourcePart: PartName
    public let relationshipId: String
    public let target: SensitiveText  // .address: hashed in any JSON export
    public let kinds: [ImageUsageKind]
}

public struct DuplicateGroup: Codable, Sendable {
    public let sha256: String
    public let parts: [PartName]  // sorted, >= 2, reachable, no thumbnail
    public let redundantFootprint: Int64
    public let sameContentType, involvesSvgPair: Bool
}
