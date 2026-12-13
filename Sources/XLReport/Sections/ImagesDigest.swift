import XLModules

/// The facts of A-03 that the screen and the Markdown section show (design 1.7 §3, §5). The images are
/// the parts of the package, the thumbnail and unreferenced ones included.
public struct ImagesDigest: Sendable {
    public static let topImageCount = 10

    public let imageCount: Int
    public let footprint: Int64  // of all images
    public let topImages: [ImageInfo]  // the heaviest first
    public let duplicateGroups: [DuplicateGroup]  // the most redundant bytes first
    public let redundantFootprint: Int64  // of all groups
    public let externalImages: [ExternalImageRef]  // `target` is an address: hash it in an export

    public init(_ report: ImagesReport) {
        imageCount = report.images.count
        footprint = report.images.reduce(0) { $0 + $1.footprint }
        topImages = Array(
            report.images.sorted { ($1.footprint, $0.part) < ($0.footprint, $1.part) }.prefix(Self.topImageCount))
        // equal groups keep the order of the report
        duplicateGroups = report.duplicateGroups.enumerated().sorted {
            ($1.element.redundantFootprint, $0.offset) < ($0.element.redundantFootprint, $1.offset)
        }.map(\.element)
        redundantFootprint = report.duplicateGroups.reduce(0) { $0 + $1.redundantFootprint }
        externalImages = report.externalImages
    }
}
