/// Whole-part counts of small parts; nothing but counters, the `ref` of each comment and the `pivotCacheId`s
/// is kept, and those up to a limit.
enum ElementCounters {
    struct Threads: Sendable {
        var threads = 0
        var replies = 0
        var rootRefs: [String] = []
    }

    /// The strings of one part, up to `limit`.
    private struct Collected {
        let limit: Kept
        var values: [String] = []
        private var kept = Kept()

        init(_ limit: Kept) {
            self.limit = limit
        }

        var isOverLimit: Bool { kept.exceeds(limit) }

        mutating func add(_ value: String) {
            kept.add(value)
            if !isOverLimit { values.append(value) }
        }

        func result() throws(PartReadError) -> [String] {
            if isOverLimit { throw PartReadError.limitExceeded(.items) }
            return values
        }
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
    static func comments(
        _ source: some ByteSource, limits: ReadLimits, maxRefs: Kept = KeptLimits.cellRefs
    ) throws -> Scanned<[String]> {
        var refs = Collected(maxRefs)
        let conformance = try read(source, limits: limits) { _, element in
            if element.name == names[comment] { refs.add(names.attribute(ref, of: element) ?? "") }
            return refs.isOverLimit ? .stop : .proceed
        }
        return Scanned(value: try refs.result(), conformance: conformance)
    }

    /// `threadedComment` elements: with `parentId` a reply, without it the root of a thread.
    static func threads(
        _ source: some ByteSource, limits: ReadLimits, maxRefs: Kept = KeptLimits.cellRefs
    ) throws -> Scanned<Threads> {
        var result = Threads()
        var roots = Collected(maxRefs)
        let conformance = try read(source, limits: limits) { _, element in
            guard element.name == names[threadedComment] else { return .proceed }
            if names.has(parentId, in: element) {
                result.replies += 1
            } else {
                result.threads += 1
                roots.add(names.attribute(ref, of: element) ?? "")
            }
            return roots.isOverLimit ? .stop : .proceed
        }
        result.rootRefs = try roots.result()
        return Scanned(value: result, conformance: conformance)
    }

    static func connections(_ source: some ByteSource, limits: ReadLimits) throws -> Scanned<Int> {
        var total = 0
        let conformance = try read(source, limits: limits) { _, element in
            if element.name == names[connection] { total += 1 }
            return .proceed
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
    static func pivotCacheIds(
        _ source: some ByteSource, limits: ReadLimits, maxIds: Kept = KeptLimits.pivotCacheIds
    ) throws -> Scanned<[String]> {
        var ids = Collected(maxIds)
        let conformance = try read(source, limits: limits) { _, element in
            if let value = names.attribute(pivotCacheId, of: element) { ids.add(value) }
            return ids.isOverLimit ? .stop : .proceed
        }
        return Scanned(value: try ids.result(), conformance: conformance)
    }

    /// Children of the root with one of the names.
    private static func count(
        _ items: [XMLName], in source: some ByteSource, limits: ReadLimits
    ) throws -> Scanned<Int> {
        let ids = items.compactMap { names[$0] }
        var total = 0
        let conformance = try read(source, limits: limits) { depth, element in
            if depth == 1, let name = element.name, ids.contains(name) { total += 1 }
            return .proceed
        }
        return Scanned(value: total, conformance: conformance)
    }

    private static func read(
        _ source: some ByteSource, limits: ReadLimits,
        visit: @escaping (Int, borrowing XMLStartElement) -> XMLDirective
    ) throws -> Conformance? {
        let handler = ElementStream(vocabulary: names.vocabulary, onStart: visit)
        return try readXML(source, vocabulary: names.vocabulary, limits: limits, handler: handler).rootConformance
    }
}
