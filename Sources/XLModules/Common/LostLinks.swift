import XLCore
import XLPackage

// A damaged workbook may have lost a relationship and kept the part it led to. An operation that removes something
// "nobody mentions" has to know of both ends: parts nothing leads to, and elements that name a lost relationship. The
// checks of the copy (`RemovablePart`, `CopyMentions`) answer for themselves.

/// The parts no relationship leads to, by their own root.
struct OrphanParts: Sendable, Equatable {
    struct Part: Sendable, Equatable {
        let part: PartName
        /// nil: not XML, or not readable.
        let root: XMLName?
    }

    let parts: [Part]

    func contains(root names: Set<String>) -> Bool { first(root: names) != nil }

    /// The local name is enough: the namespace is no reason to pass a part over.
    func first(root names: Set<String>) -> PartName? {
        parts.first { part in part.root.map { names.contains($0.localName) } ?? false }?.part
    }

    static func isOrphan(_ part: PartName, _ context: AnalysisContext) -> Bool {
        part.relationshipsSource == nil && part.asciiLowercased != PartName.contentTypes.asciiLowercased
            && context.graph.incoming(to: part).isEmpty
    }

    static func load(from package: any ReadOnlyPackage, context: AnalysisContext) async throws -> OrphanParts {
        try await context.memo.value(for: MemoKey<OrphanParts>("orphanParts")) {
            OrphanParts(
                parts: try context.index.parts.filter { isOrphan($0, context) }.map { part in
                    try Task.checkCancellation()
                    return Part(part: part, root: try root(of: part, package, context.limits))
                })
        }
    }

    private static func root(
        of part: PartName, _ package: any ReadOnlyPackage, _ limits: ReadLimits
    ) throws -> XMLName? {
        let vocabulary = XMLVocabulary([])
        do {
            return try readXML(
                package.stream(part), vocabulary: vocabulary, limits: limits,
                handler: ElementStream(vocabulary: vocabulary) { _, _ in .stop }
            ).rootName
        } catch let error as PartReadError {
            if case .io = error { throw error }
            return nil
        }
    }
}

/// Whether some part names a relationship its `.rels` does not have: it may have led to any part of the package.
/// Hyperlinks lead to no part and do not count. The sheets of an .xlsb are not looked into.
enum LostLinks {
    static func areThere(in package: any ReadOnlyPackage, context: AnalysisContext) async throws -> Bool {
        try await context.memo.value(for: MemoKey<Bool>("lostLinks")) { try await find(package, context) }
    }

    private static func find(_ package: any ReadOnlyPackage, _ context: AnalysisContext) async throws -> Bool {
        let sheets = Set(UseScanner.worksheets(context))
        let kinds = MentionParts(package, context)
        for part in context.index.parts where !sheets.contains(part) {
            try Task.checkCancellation()
            guard let reading = try kinds.reading(of: part), reading != .binary else { continue }
            if try names(lostLinkIn: part, package, context) { return true }
        }
        let readable = try sheets.filter { try kinds.reading(of: $0) != .binary }
        let answers = try await forEachPart(readable.sorted(), width: context.limits.maxConcurrentPartReads) { part in
            do {
                let scan = try await SheetScanner.scan(part, of: package, context: context)
                if scan.refusal != .notWorksheet, !scan.isOverLimit {
                    let known = known(to: part, context)
                    return scan.relationships.contains { !known.contains($0) }
                }
            } catch let error as PartReadError {
                if case .io = error { throw error }
                return true
            } catch is AnalysisMemoError {
            }
            return try names(lostLinkIn: part, package, context)
        }
        return answers.contains(true)
    }

    private static func known(to part: PartName, _ context: AnalysisContext) -> Set<String> {
        Set(context.graph.relationships(from: part).map(\.id))
    }

    private static func names(
        lostLinkIn part: PartName, _ package: any ReadOnlyPackage, _ context: AnalysisContext
    ) throws -> Bool {
        let handler = Finder(known: known(to: part, context))
        do {
            _ = try readXML(
                package.stream(part), vocabulary: Finder.vocabulary, limits: context.limits, handler: handler)
        } catch let error as PartReadError {
            if case .io = error { throw error }
            // what it names is not known
            return true
        }
        return handler.found
    }

    private final class Finder: XMLEventHandler {
        private static let hyperlink = XMLName(.spreadsheetML, "hyperlink")
        /// Of parts that name nothing, and may be large.
        private static let silent = ["sst", "styleSheet", "calcChain", "pivotCacheRecords"].map {
            XMLName(.spreadsheetML, $0)
        }
        static let vocabulary = XMLVocabulary([hyperlink] + silent)
        private static let hyperlinkID = vocabulary.id(of: hyperlink)
        private static let silentIDs = Set(silent.compactMap(vocabulary.id(of:)))

        private let known: Set<String>
        private(set) var found = false

        init(known: Set<String>) { self.known = known }

        func start(_ element: borrowing XMLStartElement) -> XMLDirective {
            if let name = element.name {
                if element.depth == 0, Self.silentIDs.contains(name) { return .stop }
                if name == Self.hyperlinkID { return .proceed }
            }
            for (_, id) in element.attributes(in: .officeRelationships) where !id.isEmpty && !known.contains(id) {
                found = true
            }
            for (name, id) in element.attributes(in: .vmlOffice)
            where name == "relid" && !id.isEmpty && !known.contains(id) {
                found = true
            }
            return found ? .stop : .proceed
        }
    }
}
