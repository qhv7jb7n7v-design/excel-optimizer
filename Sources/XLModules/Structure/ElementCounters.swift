/// Whole-part counts of small parts; nothing but counters and the `ref` of each comment is kept.
///
/// The reader resolves no local names in the Microsoft namespaces of slicers, timelines, threaded comments
/// and persons, so their items are told apart by shape: a child of the root in such a namespace that carries
/// the attribute the schema requires of an item ([MS-XLSX]). `extLst`, the other child there, has none.
enum ElementCounters {
    struct Threads: Sendable {
        var threads = 0
        var replies = 0
        var rootRefs: [String] = []
    }

    private static let comment = XMLName(.spreadsheetML, "comment")
    private static let connection = XMLName(.spreadsheetML, "connection")
    private static let ref = XMLName(nil, "ref")
    private static let parentId = XMLName(nil, "parentId")
    private static let id = XMLName(nil, "id")
    private static let name = XMLName(nil, "name")
    private static let pivotCacheId = XMLName(nil, "pivotCacheId")
    private static let names = Names([comment, connection, ref, parentId, id, name, pivotCacheId])

    /// One entry per `<comment>`: its `ref`.
    static func comments(_ source: some ByteSource, limits: ReadLimits) throws -> Scanned<[String]> {
        var refs: [String] = []
        let conformance = try read(source, limits: limits) { _, element in
            if element.name == names[comment] { refs.append(names.attribute(ref, of: element) ?? "") }
        }
        return Scanned(value: refs, conformance: conformance)
    }

    /// `threadedComment` elements: with `parentId` a reply, without it the root of a thread.
    static func threads(_ source: some ByteSource, limits: ReadLimits) throws -> Scanned<Threads> {
        var result = Threads()
        let conformance = try read(source, limits: limits) { depth, element in
            guard isItem(depth, element, with: id) else { return }
            if names.has(parentId, in: element) {
                result.replies += 1
            } else {
                result.threads += 1
                result.rootRefs.append(names.attribute(ref, of: element) ?? "")
            }
        }
        return Scanned(value: result, conformance: conformance)
    }

    static func connections(_ source: some ByteSource, limits: ReadLimits) throws -> Scanned<Int> {
        var total = 0
        let conformance = try read(source, limits: limits) { _, element in
            if element.name == names[connection] { total += 1 }
        }
        return Scanned(value: total, conformance: conformance)
    }

    /// Slicers or timelines of one part; a part holds several.
    static func namedItems(_ source: some ByteSource, limits: ReadLimits) throws -> Scanned<Int> {
        try items(source, with: name, limits: limits)
    }

    static func persons(_ source: some ByteSource, limits: ReadLimits) throws -> Scanned<Int> {
        try items(source, with: id, limits: limits)
    }

    /// Every `pivotCacheId` of a pivot cache, a slicer cache or a timeline cache ([MS-XLSX]).
    static func pivotCacheIds(_ source: some ByteSource, limits: ReadLimits) throws -> Scanned<[String]> {
        var ids: [String] = []
        let conformance = try read(source, limits: limits) { _, element in
            if let value = names.attribute(pivotCacheId, of: element) { ids.append(value) }
        }
        return Scanned(value: ids, conformance: conformance)
    }

    private static func items(
        _ source: some ByteSource, with required: XMLName, limits: ReadLimits
    ) throws -> Scanned<Int> {
        var total = 0
        let conformance = try read(source, limits: limits) { depth, element in
            if isItem(depth, element, with: required) { total += 1 }
        }
        return Scanned(value: total, conformance: conformance)
    }

    private static func isItem(_ depth: Int, _ element: borrowing XMLStartElement, with required: XMLName) -> Bool {
        guard depth == 1, case .other = element.namespace else { return false }
        return names.has(required, in: element)
    }

    private static func read(
        _ source: some ByteSource, limits: ReadLimits,
        visit: @escaping (Int, borrowing XMLStartElement) -> Void
    ) throws -> Conformance? {
        let handler = ElementStream(vocabulary: names.vocabulary) { depth, element in
            visit(depth, element)
            return .proceed
        }
        return try readXML(source, vocabulary: names.vocabulary, limits: limits, handler: handler).rootConformance
    }
}
