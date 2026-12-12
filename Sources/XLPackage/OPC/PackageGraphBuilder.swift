/// Reads the metadata parts of a package (F-03).
public enum PackageGraphBuilder {
    public static func readContentTypes(
        _ package: ZipPackage, limits: ReadLimits
    ) throws(PartReadError) -> ContentTypes {
        let bytes = try metadata(.contentTypes, of: package, limits: limits)
        return try ContentTypes.parse(bytes, index: package.index, limits: limits)
    }

    /// The relationships held by the `.rels` part `part`, in file order.
    public static func readRelationships(
        _ package: ZipPackage, part: PartName, limits: ReadLimits
    ) throws(PartReadError) -> [Relationship] {
        guard let owner = part.relationshipsSource else { throw PartReadError.missing }
        let source: PartName?
        switch owner {
        case .packageRoot: source = nil
        // spelled as the ZIP entry, like every other part name of the graph
        case .part(let name): source = package.index.entry(for: name)?.part ?? name
        }
        let bytes = try metadata(part, of: package, limits: limits)
        return try Relationship.parse(bytes, source: source, index: package.index, limits: limits)
    }

    /// A whole metadata part, size and CRC checked before any XML is looked at.
    private static func metadata(
        _ part: PartName, of package: ZipPackage, limits: ReadLimits
    ) throws(PartReadError) -> [UInt8] {
        try package.stream(part).readAll(maxBytes: limits.maxMetadataPartBytes)
    }
}
