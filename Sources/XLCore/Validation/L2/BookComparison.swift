import Crypto
import XLPackage

// Two workbooks compared without a plan (`xlopt validate`; design 3.2, section 5.6). Sheets go through the normal form
// of L2 and the rules of conditional formatting, relationships and content types through their models, every other part
// by its content. The result names parts, checks and rows, never a value.

public enum BookSide: String, Codable, Sendable, CaseIterable {
    case source, copy
}

public struct BookPartDifference: Codable, Sendable, Hashable, Comparable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        /// Only the source has the part; nothing the optimizer removes on purpose.
        case missing
        /// Only the copy has it.
        case added
        /// Other content.
        case changed
        /// The relationships of a part (`part` is the `.rels`).
        case relationships
        case contentType
    }

    public let part: PartName
    public let kind: Kind

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.part != rhs.part ? lhs.part < rhs.part : lhs.kind.rawValue < rhs.kind.rawValue
    }
}

/// A part the copy lacks and that no user misses: Excel makes it again, or it held no data of the workbook.
/// Not a difference, and never passed over in silence.
public struct BookExpectedAbsence: Codable, Sendable, Hashable, Comparable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case calcChain, thumbnail, printerSettings
    }

    public let part: PartName
    public let kind: Kind

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.part != rhs.part ? lhs.part < rhs.part : lhs.kind.rawValue < rhs.kind.rawValue
    }
}

/// What could not be compared: neither "the same" nor "different".
public struct BookUnreadablePart: Codable, Sendable, Hashable, Comparable {
    public enum Reason: String, Codable, Sendable, CaseIterable {
        /// The data do not unpack to what the archive says.
        case damaged
        /// Over a limit of safe reading.
        case limit
        /// Not well-formed, or with a DTD.
        case xml
        case io
        /// Read, but the check of the sheet can say nothing certain about it.
        case unclear
    }

    public let part: PartName
    /// nil: it is not known which one.
    public let side: BookSide?
    public let reason: Reason

    public static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.part != rhs.part { return lhs.part < rhs.part }
        if lhs.side != rhs.side { return (lhs.side?.rawValue ?? "") > (rhs.side?.rawValue ?? "") }
        return lhs.reason.rawValue < rhs.reason.rawValue
    }
}

public enum BookComparisonOutcome: String, Codable, Sendable, CaseIterable {
    case same, different
    /// No difference was found, but something could not be read.
    case incomplete
}

public struct BookComparisonResult: Codable, Sendable, Hashable {
    /// Each list holds this many at most; the counts are exact.
    public static let listLimit = 100

    public let outcome: BookComparisonOutcome
    /// Parts in both workbooks.
    public let partsCompared: Int
    /// Worksheets among them.
    public let sheetsCompared: Int
    /// Sorted; `unreadable` is never one of the checks here.
    public let sheetDifferences: [L2Difference]
    public let sheetDifferenceCount: Int
    public let partDifferences: [BookPartDifference]
    public let partDifferenceCount: Int
    public let expectedAbsences: [BookExpectedAbsence]
    public let expectedAbsenceCount: Int
    public let unreadable: [BookUnreadablePart]
    public let unreadableCount: Int

    init(
        partsCompared: Int, sheetsCompared: Int, sheetDifferences: Set<L2Difference>,
        partDifferences: Set<BookPartDifference>, expectedAbsences: Set<BookExpectedAbsence>,
        unreadable: Set<BookUnreadablePart>
    ) {
        func shown<Item: Comparable>(_ items: Set<Item>) -> [Item] { Array(items.sorted().prefix(Self.listLimit)) }
        self.partsCompared = partsCompared
        self.sheetsCompared = sheetsCompared
        self.sheetDifferences = shown(sheetDifferences)
        sheetDifferenceCount = sheetDifferences.count
        self.partDifferences = shown(partDifferences)
        partDifferenceCount = partDifferences.count
        self.expectedAbsences = shown(expectedAbsences)
        expectedAbsenceCount = expectedAbsences.count
        self.unreadable = shown(unreadable)
        unreadableCount = unreadable.count
        outcome =
            !sheetDifferences.isEmpty || !partDifferences.isEmpty
            ? .different : unreadable.isEmpty ? .same : .incomplete
    }
}

public enum BookComparison {
    /// False: rejected by Preflight, or a binary workbook, whose sheets nothing here can read.
    public static func canRead(_ book: PreflightResult) -> Bool {
        book.package is ZipPackage && book.context != nil && book.format.kind != .xlsb
    }

    /// Both workbooks are untrusted input: the limits of the analysis hold for both. nil unless `canRead` both.
    public static func compare(
        source: PreflightResult, copy: PreflightResult
    ) async throws(CancellationError) -> BookComparisonResult? {
        guard let old = Book(source), let new = Book(copy) else { return nil }
        let run = BookComparisonRun(old: old, new: new)
        try await run.run()
        return run.result
    }
}

// MARK: - the run

private struct Book: Sendable {
    let package: ZipPackage
    let context: AnalysisContext
    let mainPart: PartName
    let limits: ReadLimits
    /// Worksheets the workbook names, by OPC key.
    let worksheets: Set<String>

    init?(_ result: PreflightResult) {
        guard BookComparison.canRead(result), let opened = result.package as? ZipPackage,
            let context = result.context, let mainPart = result.format.mainPart
        else { return nil }
        self.context = context
        self.mainPart = mainPart
        limits = context.limits
        // what Preflight has read says nothing about this pass
        package = ZipPackage(
            file: opened.file, index: opened.index, limits: limits,
            budget: DecompressionBudget(limit: limits.maxTotalUncompressedBytes))
        worksheets = Set(
            context.sheets.entries.filter { $0.kind == .worksheet }.compactMap { $0.part?.asciiLowercased })
    }

    var graph: PackageGraph { context.graph }

    func has(_ part: PartName) -> Bool { package.index.entry(for: part)?.part != nil }

    func hasUnreadableRelationships(of rels: PartName) -> Bool {
        graph.unreadableRelationshipParts.contains { $0.part.asciiLowercased == rels.asciiLowercased }
    }
}

private final class BookComparisonRun {
    private let old: Book
    private let new: Book
    private var parts = 0
    private var sheets = 0
    private var sheetDifferences: Set<L2Difference> = []
    private var partDifferences: Set<BookPartDifference> = []
    private var expected: Set<BookExpectedAbsence> = []
    private var unreadable: Set<BookUnreadablePart> = []
    /// By OPC key.
    private var expectedParts: Set<String> = []

    init(old: Book, new: Book) {
        self.old = old
        self.new = new
    }

    var result: BookComparisonResult {
        BookComparisonResult(
            partsCompared: parts, sheetsCompared: sheets, sheetDifferences: sheetDifferences,
            partDifferences: partDifferences, expectedAbsences: expected, unreadable: unreadable)
    }

    private func checkCancellation() throws(CancellationError) {
        if Task.isCancelled { throw CancellationError() }
    }

    private func differs(_ part: PartName, _ kind: BookPartDifference.Kind) {
        partDifferences.insert(BookPartDifference(part: part, kind: kind))
    }

    func run() async throws(CancellationError) {
        let oldParts = old.package.index.parts
        findExpected(oldParts)
        var common: [(old: PartName, new: PartName)] = []
        for part in oldParts where part.relationshipsSource == nil {
            if let twin = new.package.index.entry(for: part)?.part {
                common.append((part, twin))
            } else if !expectedParts.contains(part.asciiLowercased) {
                differs(part, .missing)
            }
        }
        for part in new.package.index.parts where part.relationshipsSource == nil && !old.has(part) {
            differs(part, .added)
        }
        compareRelationships()

        let styles = try stylesOfBoth()
        for pair in common {
            try checkCancellation()
            parts += 1
            if pair.old.asciiLowercased == PartName.contentTypes.asciiLowercased { continue }  // part by part below
            if old.graph.contentTypes.contentType(of: pair.old) != new.graph.contentTypes.contentType(of: pair.new) {
                differs(pair.old, .contentType)
            }
            let isSheet =
                old.worksheets.contains(pair.old.asciiLowercased) && new.worksheets.contains(pair.new.asciiLowercased)
            if isSheet { sheets += 1 }
            try await compare(pair.old, pair.new, isSheet: isSheet, styles: styles)
        }
    }

    // MARK: parts that go on purpose

    private static let expectedKinds: [String: BookExpectedAbsence.Kind] = [
        "calcChain": .calcChain, "pkg:metadata/thumbnail": .thumbnail, "printerSettings": .printerSettings,
    ]

    /// A part the copy lacks, to which only relationships of one of these kinds led, all of them gone too.
    private func findExpected(_ parts: [PartName]) {
        for part in parts where part.relationshipsSource == nil && !new.has(part) {
            let incoming = old.graph.incoming(to: part)
            guard let first = incoming.first, let kind = Self.expectedKinds[first.kind.rawValue],
                incoming.allSatisfy({ relationship in
                    Self.expectedKinds[relationship.kind.rawValue] == kind
                        && !new.graph.relationships(from: relationship.source).contains { $0.id == relationship.id }
                })
            else { continue }
            expectedParts.insert(part.asciiLowercased)
            expected.insert(BookExpectedAbsence(part: part, kind: kind))
        }
    }

    private func isExpected(_ relationship: Relationship) -> Bool {
        if case .part(let target) = relationship.target { return expectedParts.contains(target.asciiLowercased) }
        return false
    }

    // MARK: relationships

    /// As a list by id; the order in the file and an empty `.rels` mean nothing.
    private func compareRelationships() {
        var seen: Set<String> = []
        for rels in old.package.index.parts + new.package.index.parts {
            guard let owner = rels.relationshipsSource, seen.insert(rels.asciiLowercased).inserted else { continue }
            let source: PartName?
            switch owner {
            case .packageRoot: source = nil
            case .part(let part):
                // a part that is missing or new is one difference, not two
                guard let known = old.package.index.entry(for: part)?.part, new.has(part) else { continue }
                source = known
            }
            if old.has(rels) && new.has(rels) { parts += 1 }
            var isReadable = true
            for (book, side) in [(old, BookSide.source), (new, .copy)] where book.hasUnreadableRelationships(of: rels) {
                unreadable.insert(BookUnreadablePart(part: rels, side: side, reason: .xml))
                isReadable = false
            }
            guard isReadable else { continue }
            let before = relationships(of: source, in: old).filter { !isExpected($0) }
            let after = relationships(of: source, in: new)
            if before.map(Self.key) != after.map(Self.key) { differs(rels, .relationships) }
        }
    }

    /// Part names compare without case, as OPC does: the two archives may spell one name in two ways.
    private func relationships(of source: PartName?, in book: Book) -> [Relationship] {
        let own = source.flatMap { book.package.index.entry(for: $0)?.part }
        return book.graph.relationships(from: source == nil ? nil : own ?? source)
    }

    private static func key(_ relationship: Relationship) -> [String] {
        let target: [String] =
            switch relationship.target {
            case .part(let part): ["part", part.asciiLowercased]
            case .missingPart(let part): ["missing", part.asciiLowercased]
            case .external(let address): ["external", address]
            case .fragment: ["fragment"]
            }
        return [relationship.id, relationship.typeURI] + target
    }

    // MARK: content

    /// nil: they say nothing certain, so no sheet that changed can be judged.
    private struct Styles {
        let old: L2Styles?
        let new: L2Styles?
        /// The same bytes: then a sheet with the same bytes looks the same, whatever they mean.
        let areSame: Bool
    }

    private func stylesOfBoth() throws(CancellationError) -> Styles {
        func part(_ book: Book) -> Result<PartName?, PartReadError> {
            do throws(PartReadError) {
                return .success(try L2Styles.part(graph: book.graph, mainPart: book.mainPart))
            } catch {
                return .failure(error)
            }
        }
        func read(_ part: Result<PartName?, PartReadError>, _ book: Book) -> L2Styles? {
            do throws(PartReadError) {
                guard let part = try part.get() else { return L2Styles.none }
                return try L2Styles.read(try book.package.stream(part), limits: book.limits)
            } catch {
                return nil
            }
        }
        let (before, after) = (part(old), part(new))
        let areSame: Bool
        switch (before, after) {
        case (.success(nil), .success(nil)): areSame = true
        case (.success(let first?), .success(let second?)):
            let expected = try digest(first, in: old, .source)
            areSame = try digest(second, in: new, .copy) == expected && expected != nil
        default: areSame = false
        }
        let styles = Styles(old: read(before, old), new: read(after, new), areSame: areSame)
        try checkCancellation()
        return styles
    }

    private func reason(_ error: PartReadError) -> BookUnreadablePart.Reason {
        switch error {
        case .crcMismatch, .sizeMismatch, .inflate, .missing: .damaged
        case .limitExceeded: .limit
        case .xml, .dtdForbidden: .xml
        case .io: .io
        }
    }

    /// SHA-256 of the unpacked part; nil: it does not read, and that is noted.
    private func digest(
        _ part: PartName, in book: Book, _ side: BookSide, of source: (any ByteSource)? = nil
    ) throws(CancellationError) -> SHA256Digest? {
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 256 << 10)
        do throws(PartReadError) {
            let stream: any ByteSource
            if let source { stream = source } else { stream = try book.package.stream(part) }
            while !Task.isCancelled {
                var outcome: Result<Int, PartReadError> = .success(0)
                buffer.withUnsafeMutableBytes { bytes in
                    do throws(PartReadError) {
                        outcome = .success(try stream.read(into: bytes))
                    } catch {
                        outcome = .failure(error)
                    }
                }
                let count = try outcome.get()
                if count == 0 { break }
                buffer.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[..<count])) }
            }
        } catch {
            try checkCancellation()
            unreadable.insert(BookUnreadablePart(part: part, side: side, reason: reason(error)))
            return nil
        }
        try checkCancellation()
        return hasher.finalize()
    }

    private func compare(
        _ part: PartName, _ twin: PartName, isSheet: Bool, styles: Styles
    ) async throws(CancellationError) {
        let before = try digest(part, in: old, .source)
        let after = try digest(twin, in: new, .copy)
        guard let before, let after else { return }
        // also for a sheet with the same bytes: its relationships may be gone
        let removed = try comparePrinterReferences(part, twin, isSheet: isSheet)
        if isSheet {
            if before != after || !styles.areSame { try await compareSheet(part, twin, styles) }
            return
        }
        guard before != after else { return }
        // a chart sheet without its printer settings: the same bytes but for the reference
        if !removed.isEmpty, try matchesWithout(removed, part, after) { return }
        differs(part, .changed)
    }

    private func compareSheet(
        _ part: PartName, _ twin: PartName, _ styles: Styles
    ) async throws(CancellationError) {
        guard let before = styles.old, let after = styles.new,
            let related = try? L2Areas.related(
                to: part, graph: old.graph, package: old.package, limits: old.limits)
        else {
            try checkCancellation()
            unreadable.insert(BookUnreadablePart(part: part, side: nil, reason: .unclear))
            return
        }
        let found: [L2Difference]
        do throws(L2Error) {
            found = try await DeclaredChanges.check(
                part, source: L2SheetSource(part, in: old.package), copy: L2SheetSource(twin, in: new.package),
                sourceStyles: before, copyStyles: after, related: related, edit: nil, limits: old.limits)
        } catch {
            throw CancellationError()
        }
        for difference in found {
            if difference.check == .unreadable {
                unreadable.insert(BookUnreadablePart(part: part, side: nil, reason: .unclear))
            } else {
                sheetDifferences.insert(difference)
            }
        }
    }

    // MARK: printer settings

    /// The normal form lets the `r:id` of `pageSetup` go. It may go only with its relationship, and must then.
    /// Returns the ids that went from the relationships with their parts.
    private func comparePrinterReferences(
        _ part: PartName, _ twin: PartName, isSheet: Bool
    ) throws(CancellationError) -> Set<String> {
        let links = old.graph.relationships(from: part).filter { $0.kind.rawValue == "printerSettings" }
        guard !links.isEmpty else { return [] }
        let removed = Set(links.filter(isExpected).map(\.id))
        guard let before = references(part, in: old, .source), let after = references(twin, in: new, .copy) else {
            try checkCancellation()
            return []
        }
        try checkCancellation()
        let kept = Set(links.map(\.id)).subtracting(removed)
        let isBroken = !after.all.isDisjoint(with: removed)
        let isLost = !before.all.intersection(kept).isSubset(of: after.all)
        if isBroken || isLost {
            if isSheet {
                sheetDifferences.insert(L2Difference(part: part, check: .otherElements))
            } else {
                differs(part, .changed)
            }
        }
        return removed
    }

    private func references(_ part: PartName, in book: Book, _ side: BookSide) -> BookReferences? {
        let handler = BookReferences()
        do throws(PartReadError) {
            let summary = try XMLReader(vocabulary: BookReferences.vocabulary, limits: book.limits)
                .parse(try book.package.stream(part), handler: handler)
            return summary.cancelled ? nil : handler
        } catch {
            unreadable.insert(BookUnreadablePart(part: part, side: side, reason: reason(error)))
            return nil
        }
    }

    /// The source without the references to `ids` is the copy.
    private func matchesWithout(
        _ ids: Set<String>, _ part: PartName, _ digest: SHA256Digest
    ) throws(CancellationError) -> Bool {
        guard let references = references(part, in: old, .source) else { return false }
        let wanted = ids.sorted()
        let count = wanted.reduce(0) { $0 + (references.pageSetups[$1] ?? 0) }
        guard count > 0 else { return false }
        let edit = SpliceEdit(
            selector: .pageSetup(relationshipIds: wanted), removal: .attribute(XMLName(.officeRelationships, "id")),
            expectedMatches: count)
        guard let first = try? old.package.stream(part),
            let ranges = try? XMLSplice.locate([edit], in: first, limits: old.limits),
            let second = try? old.package.stream(part)
        else {
            try checkCancellation()
            return false
        }
        return try self.digest(part, in: old, .source, of: SplicedSource(second, ranges: ranges)) == digest
    }
}

/// Which relationships a sheet names.
private final class BookReferences: XMLEventHandler {
    private static let pageSetup = XMLName(.spreadsheetML, "pageSetup")
    private static let id = XMLName(.officeRelationships, "id")
    static let vocabulary = XMLVocabulary([pageSetup, id])
    private let pageSetupID = vocabulary.id(of: pageSetup)
    private let attributeID = vocabulary.id(of: id)

    private(set) var all: Set<String> = []
    private(set) var pageSetups: [String: Int] = [:]

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        for (_, value) in element.attributes(in: .officeRelationships) { all.insert(value) }
        if element.name != nil, element.name == pageSetupID, let attributeID, let id = element.attribute(attributeID) {
            pageSetups[id, default: 0] += 1
        }
        return .proceed
    }
}
