/// Short reads: the attributes of a root and, where needed, of its first child, then the parse stops.
enum PartRootReaders {
    struct Table: Sendable {
        var name, displayName, ref, tableType: String?
    }

    struct PivotTable: Sendable {
        var name, cacheId: String?
    }

    struct PivotCache: Sendable {
        var recordCount, refreshOnLoad, saveData, sourceType: String?
    }

    struct ExternalLink: Sendable {
        var kind: ExternalLinkKind?
        var relationshipId: String?
    }

    struct SharedStrings: Sendable {
        var count, uniqueCount: String?
    }

    private static let name = XMLName(nil, "name")
    private static let displayName = XMLName(nil, "displayName")
    private static let ref = XMLName(nil, "ref")
    private static let tableType = XMLName(nil, "tableType")
    private static let cacheId = XMLName(nil, "cacheId")
    private static let recordCount = XMLName(nil, "recordCount")
    private static let refreshOnLoad = XMLName(nil, "refreshOnLoad")
    private static let saveData = XMLName(nil, "saveData")
    private static let count = XMLName(nil, "count")
    private static let uniqueCount = XMLName(nil, "uniqueCount")
    private static let type = XMLName(nil, "type")
    private static let relationshipId = XMLName(.officeRelationships, "id")
    private static let cacheSource = XMLName(.spreadsheetML, "cacheSource")
    private static let externalBook = XMLName(.spreadsheetML, "externalBook")
    private static let ddeLink = XMLName(.spreadsheetML, "ddeLink")
    private static let oleLink = XMLName(.spreadsheetML, "oleLink")
    private static let names = Names([
        name, displayName, ref, tableType, cacheId, recordCount, refreshOnLoad, saveData, count, uniqueCount,
        type, relationshipId, cacheSource, externalBook, ddeLink, oleLink,
    ])

    static func table(_ source: some ByteSource, limits: ReadLimits) throws -> Scanned<Table> {
        var result = Table()
        let conformance = try read(source, limits: limits) { element in
            result = Table(
                name: names.attribute(name, of: element),
                displayName: names.attribute(displayName, of: element),
                ref: names.attribute(ref, of: element),
                tableType: names.attribute(tableType, of: element))
        }
        return Scanned(value: result, conformance: conformance)
    }

    static func pivotTable(_ source: some ByteSource, limits: ReadLimits) throws -> Scanned<PivotTable> {
        var result = PivotTable()
        let conformance = try read(source, limits: limits) { element in
            result = PivotTable(
                name: names.attribute(name, of: element), cacheId: names.attribute(cacheId, of: element))
        }
        return Scanned(value: result, conformance: conformance)
    }

    static func pivotCache(_ source: some ByteSource, limits: ReadLimits) throws -> Scanned<PivotCache> {
        var result = PivotCache()
        let conformance = try read(source, limits: limits) { element in
            result.recordCount = names.attribute(recordCount, of: element)
            result.refreshOnLoad = names.attribute(refreshOnLoad, of: element)
            result.saveData = names.attribute(saveData, of: element)
        } child: { element in
            if element.name == names[cacheSource] { result.sourceType = names.attribute(type, of: element) }
        }
        return Scanned(value: result, conformance: conformance)
    }

    static func externalLink(_ source: some ByteSource, limits: ReadLimits) throws -> Scanned<ExternalLink> {
        var result = ExternalLink()
        let conformance = try read(source, limits: limits) { _ in
        } child: { element in
            if element.name == names[externalBook] {
                result.kind = .externalBook
            } else if element.name == names[ddeLink] {
                result.kind = .dde
            } else if element.name == names[oleLink] {
                result.kind = .ole
            }
            result.relationshipId = names.attribute(relationshipId, of: element)
        }
        return Scanned(value: result, conformance: conformance)
    }

    static func sharedStrings(_ source: some ByteSource, limits: ReadLimits) throws -> Scanned<SharedStrings> {
        var result = SharedStrings()
        let conformance = try read(source, limits: limits) { element in
            result = SharedStrings(
                count: names.attribute(count, of: element),
                uniqueCount: names.attribute(uniqueCount, of: element))
        }
        return Scanned(value: result, conformance: conformance)
    }

    /// Stops at the root, or at its first child when `child` is given. Returns the variant of the root.
    private static func read(
        _ source: some ByteSource, limits: ReadLimits,
        root: @escaping (borrowing XMLStartElement) -> Void,
        child: ((borrowing XMLStartElement) -> Void)? = nil
    ) throws -> Conformance? {
        let handler = ElementStream(vocabulary: names.vocabulary) { depth, element in
            if depth == 0 {
                root(element)
                return child == nil ? .stop : .proceed
            }
            child?(element)
            return .stop
        }
        return try readXML(source, vocabulary: names.vocabulary, limits: limits, handler: handler).rootConformance
    }
}
