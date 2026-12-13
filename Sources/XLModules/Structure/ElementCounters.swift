/// Whole-part counts of small parts; nothing but counters and the `ref` of each comment is kept.
enum ElementCounters {
    struct Threads: Sendable {
        var threads = 0
        var replies = 0
        var rootRefs: [String] = []
    }

    private static let comment = XMLName(.spreadsheetML, "comment")
    private static let threadedComment = XMLName(.threadedComments, "threadedComment")
    private static let person = XMLName(.threadedComments, "person")
    private static let slicer = XMLName(.spreadsheetML2009, "slicer")
    private static let timeline = XMLName(.spreadsheetML2010, "timeline")
    private static let connection = XMLName(.spreadsheetML, "connection")
    private static let ref = XMLName(nil, "ref")
    private static let parentId = XMLName(nil, "parentId")
    private static let pivotCacheId = XMLName(nil, "pivotCacheId")
    private static let names = Names([
        comment, threadedComment, person, slicer, timeline, connection, ref, parentId, pivotCacheId,
    ])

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
            guard element.name == names[threadedComment] else { return }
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
    static func slicersAndTimelines(_ source: some ByteSource, limits: ReadLimits) throws -> Scanned<Int> {
        try count([slicer, timeline], in: source, limits: limits)
    }

    static func persons(_ source: some ByteSource, limits: ReadLimits) throws -> Scanned<Int> {
        try count([person], in: source, limits: limits)
    }

    /// Every `pivotCacheId` of a pivot cache, a slicer cache or a timeline cache ([MS-XLSX]).
    static func pivotCacheIds(_ source: some ByteSource, limits: ReadLimits) throws -> Scanned<[String]> {
        var ids: [String] = []
        let conformance = try read(source, limits: limits) { _, element in
            if let value = names.attribute(pivotCacheId, of: element) { ids.append(value) }
        }
        return Scanned(value: ids, conformance: conformance)
    }

    /// Children of the root with one of the names.
    private static func count(
        _ items: [XMLName], in source: some ByteSource, limits: ReadLimits
    ) throws -> Scanned<Int> {
        let ids = items.compactMap { names[$0] }
        var total = 0
        let conformance = try read(source, limits: limits) { depth, element in
            if depth == 1, let name = element.name, ids.contains(name) { total += 1 }
        }
        return Scanned(value: total, conformance: conformance)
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
