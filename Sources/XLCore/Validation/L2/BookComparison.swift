import Crypto
import XLPackage

// Two workbooks compared without a plan (`xlopt validate`; design 3.2, section 5.6). Sheets go through the normal form
// of L2 and the rules of conditional formatting, relationships and content types through their models, every other part
// by its content. Names and links the copy lacks are no difference when nothing in it mentions them and every number of
// a link leads where it led (design 4.2, 7.3); cell styles the copy lacks are none when nothing was on them and nothing in
// the source mentions them (design 5.2, 4.5). The result names parts, checks, rows and defined names, never a value.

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
        /// The same content, and an `[N]` in it now leads to another workbook.
        case linkTargets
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
        case calcChain, thumbnail, printerSettings, externalLink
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
        /// Names went, and it is not known whether the macros mention them.
        case macros
        /// The same of the queries of Power Query.
        case queries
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

/// A name that makes the workbooks differ.
public struct BookNameDifference: Codable, Sendable, Hashable, Comparable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        /// The copy lacks it, and `part` mentions it.
        case used
        /// The source has no such name at this place: added, changed or moved. The first one only.
        case unmatched
        /// The copy lacks it, and Excel or a macro takes it without a mention: `Auto_Open`, `Print_Area`.
        case reserved
    }

    public let kind: Kind
    public let name: SensitiveText
    /// `localSheetId`
    public let sheet: Int?
    /// Of the copy; the first one found.
    public let part: PartName

    public static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.kind != rhs.kind { return lhs.kind.rawValue < rhs.kind.rawValue }
        if lhs.name.value != rhs.name.value { return lhs.name.value < rhs.name.value }
        return lhs.sheet != rhs.sheet ? (lhs.sheet ?? -1) < (rhs.sheet ?? -1) : lhs.part < rhs.part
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
    public let nameDifferences: [BookNameDifference]
    /// True: the search stopped at `listLimit` names, there may be more.
    public let nameDifferencesGoOn: Bool
    /// What the copy lacks and nothing in it mentions, in the order of the workbook. Not a difference.
    public let removedNames: [RemovedName]
    /// Exact, without empty groups.
    public let removedNameCounts: [NameGroupCount]
    public let removedLinks: [RemovedLink]
    public let removedLinkCount: Int
    /// Parts of the copy that were searched for them; 0 if none went.
    public let partsSearched: Int
    /// Cell styles the copy lacks and nothing used. Not a difference. 0 if one of those that went is in use.
    public let removedStyleCount: Int
    /// Cell styles whose formats are on a style of the same look now. Not a difference either.
    public let mergedStyleCount: Int

    init(
        partsCompared: Int, sheetsCompared: Int, sheetDifferences: Set<L2Difference>,
        partDifferences: Set<BookPartDifference>, expectedAbsences: Set<BookExpectedAbsence>,
        unreadable: Set<BookUnreadablePart>, names: BookComparisonNames, removedStyles: Int, mergedStyles: Int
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
        nameDifferences = shown(names.differences)
        nameDifferencesGoOn = names.differencesGoOn
        removedNames = names.removed
        removedNameCounts = NameGroup.allCases.compactMap { group in
            names.counts[group].map { NameGroupCount(group: group, count: $0) }
        }
        removedLinks = names.links
        removedLinkCount = names.linkCount
        partsSearched = names.partsSearched
        removedStyleCount = removedStyles
        mergedStyleCount = mergedStyles
        outcome =
            !sheetDifferences.isEmpty || !partDifferences.isEmpty || !names.differences.isEmpty
            ? .different : unreadable.isEmpty ? .same : .incomplete
    }
}

/// What the comparison says about names and links.
struct BookComparisonNames {
    var differences: Set<BookNameDifference> = []
    var differencesGoOn = false
    var removed: [RemovedName] = []
    var counts: [NameGroup: Int] = [:]
    var links: [RemovedLink] = []
    var linkCount = 0
    var partsSearched = 0
}

/// The result and the positions the copy lacks: all of them, for the file with the full list.
public struct BookComparisonAnswer: Sendable {
    public let result: BookComparisonResult
    public let removed: RemovedList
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
        try await answer(source: source, copy: copy)?.result
    }

    public static func answer(
        source: PreflightResult, copy: PreflightResult
    ) async throws(CancellationError) -> BookComparisonAnswer? {
        guard let old = Book(source), let new = Book(copy) else { return nil }
        let run = BookComparisonRun(old: old, new: new)
        try await run.run()
        try run.list(from: source)
        return BookComparisonAnswer(result: run.result, removed: run.removed)
    }
}

// MARK: - the run

private struct Book: Sendable {
    let package: ZipPackage
    let searched: ZipPackage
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
        package = Self.package(opened, limits)
        // the search for names is one more reading of the whole workbook
        searched = Self.package(opened, limits)
        worksheets = Set(
            context.sheets.entries.filter { $0.kind == .worksheet }.compactMap { $0.part?.asciiLowercased })
    }

    private static func package(_ opened: ZipPackage, _ limits: ReadLimits) -> ZipPackage {
        ZipPackage(
            file: opened.file, index: opened.index, limits: limits,
            budget: DecompressionBudget(limit: limits.maxTotalUncompressedBytes))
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
    /// Read only if the copy lacks a part.
    private lazy var sourceNames = PartWitness(old.package, limits: old.limits)
    private var sheets = 0
    private var sheetDifferences: Set<L2Difference> = []
    private var partDifferences: Set<BookPartDifference> = []
    private var expected: Set<BookExpectedAbsence> = []
    private var unreadable: Set<BookUnreadablePart> = []
    /// By OPC key.
    private var expectedParts: Set<String> = []
    private var names = BookComparisonNames()
    /// nil: the workbook is the same, or its links are not those of the source without some.
    private var targets: LinkTargets?
    /// False: `xl/workbook.xml` is compared by its bytes.
    private var isWorkbookMatched = false
    private var removedTexts = RemovedNames([])
    private var kinds = RemovedNameKinds()
    /// Functions of the copy with a computed address.
    private var calls: L2Calls = []
    /// Of the copy: its queries read the list of all names.
    private var listReader: PartName?
    /// The names that are mentioned, by hash, and where: no more than `listLimit`.
    private var mentioned: [UInt64: PartName] = [:]
    private(set) var removed = RemovedList(names: [], links: [])
    /// By OPC key: where the numbers of links have been compared.
    private var numbersCompared: Set<String> = []
    /// By OPC key: the style sheet, if it is that of the source without some names and their samples.
    private var matchedStyles: String?
    private var removedStyles = 0
    private var mergedStyles = 0

    init(old: Book, new: Book) {
        self.old = old
        self.new = new
    }

    var result: BookComparisonResult {
        BookComparisonResult(
            partsCompared: parts, sheetsCompared: sheets, sheetDifferences: sheetDifferences,
            partDifferences: partDifferences, expectedAbsences: expected, unreadable: unreadable, names: names,
            removedStyles: removedStyles, mergedStyles: mergedStyles)
    }

    private func checkCancellation() throws(CancellationError) {
        if Task.isCancelled { throw CancellationError() }
    }

    private func differs(_ part: PartName, _ kind: BookPartDifference.Kind) {
        partDifferences.insert(BookPartDifference(part: part, kind: kind))
    }

    func run() async throws(CancellationError) {
        let oldParts = old.package.index.parts
        try matchWorkbooks()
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

        let styles = try await stylesOfBoth()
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
            if isWorkbookMatched, pair.old.asciiLowercased == old.mainPart.asciiLowercased { continue }
            if pair.old.asciiLowercased == matchedStyles { continue }
            try await compare(pair.old, pair.new, isSheet: isSheet, styles: styles)
        }
        try await searchCopy()
    }

    // MARK: names and links

    /// Which names and links went, if `xl/workbook.xml` differs in nothing else (design 4.2, 7.3). A name is matched by
    /// its bytes with the numbers of the source, a link by its part.
    private func matchWorkbooks() throws(CancellationError) {
        let workbook = old.mainPart
        guard workbook.asciiLowercased == new.mainPart.asciiLowercased,
            let before = try digest(workbook, in: old, .source),
            let after = try digest(new.mainPart, in: new, .copy), before != after
        else { return }
        do throws(SheetFormError) {
            let sourceLinks = try BookLinks.read(workbook, in: old.package, limits: old.limits)
            let copyLinks = try BookLinks.read(new.mainPart, in: new.package, limits: old.limits)
            guard
                let goneLinks = Self.gone(
                    from: sourceLinks.map { $0?.asciiLowercased }, in: copyLinks.map { $0?.asciiLowercased }
                ).positions,
                goneLinks.allSatisfy({ sourceLinks[$0].map(isLinkGone) ?? false }),
                let targets = LinkTargets(
                    source: sourceLinks, copy: copyLinks, removed: Set(goneLinks.map { UInt32($0 + 1) }))
            else { return }
            let source = try BookForm.read(try stream(workbook, old), targets: nil, limits: old.limits)
            let copy = try BookForm.read(try stream(new.mainPart, new), targets: targets, limits: old.limits)
            // what follows is judged by the right numbers, whatever else the workbook has
            self.targets = targets
            numbersCompared.insert(new.mainPart.asciiLowercased)
            for index in goneLinks { sourceLinks[index].map { _ = expectedParts.insert($0.asciiLowercased) } }
            removed = RemovedList(names: [], links: goneLinks.map { UInt32($0 + 1) })

            let goneNames = Self.gone(from: source.names.map(\.digest), in: copy.names.map(\.digest))
            guard let positions = goneNames.positions else {
                try noteUnmatched(goneNames.unmatched)
                return
            }
            guard source.differences(in: copy, names: Set(positions), links: Set(goneLinks)).isEmpty else { return }
            isWorkbookMatched = true
            removed = RemovedList(names: positions.map { UInt32($0) }, links: removed.links)
            removedTexts = RemovedNames(positions.map { source.names[$0].text })
            guard !positions.isEmpty else { return }
            let macroSheets = ReservedNames.macroSheets(old.context)
            kinds = try RemovedNameKinds.read(
                Set(positions), try stream(workbook, old), macroSheets: macroSheets, limits: old.limits)
            let left = try NameCallers.read(
                { () throws(SheetFormError) in try stream(new.mainPart, new) }, macroSheets: macroSheets,
                limits: old.limits)
            removedTexts = RemovedNames(positions.map { source.names[$0].text }, callers: left.callers)
            note(left.own, in: new.mainPart)
        } catch {
            // it is not known what differs, only that the bytes do
            try checkCancellation()
        }
    }

    /// The positions of `source` that `copy` lacks; nil: it is not the source without some, and `unmatched` is the
    /// first item of the copy the source does not have there.
    private static func gone<Item: Equatable>(
        from source: [Item], in copy: [Item]
    ) -> (positions: [Int]?, unmatched: Int) {
        var positions: [Int] = []
        var next = 0
        for (index, item) in source.enumerated() {
            if next < copy.count, copy[next] == item { next += 1 } else { positions.append(index) }
        }
        return (next == copy.count ? positions : nil, next)
    }

    /// The part, its relationship and everything that says it is an external link: else it is a lost part.
    private func isLinkGone(_ part: PartName) -> Bool {
        !new.has(part) && isUnrelated(part)
            && RemovablePart.isExternalLink(
                part, in: old.graph, package: old.package, witness: sourceNames, limits: old.limits)
    }

    private func stream(_ part: PartName, _ book: Book) throws(SheetFormError) -> any ByteSource {
        do throws(PartReadError) {
            return try book.package.stream(part)
        } catch {
            throw .unreadable(row: nil)
        }
    }

    private func noteUnmatched(_ position: Int) throws(SheetFormError) {
        let part = new.mainPart
        do throws(PartReadError) {
            try RemovedList.readNames([UInt32(position)], try new.package.stream(part), limits: old.limits) { name, _ in
                names.differences.insert(
                    BookNameDifference(kind: .unmatched, name: Self.clipped(name.name), sheet: name.sheet, part: part))
            }
        } catch {
            throw .unreadable(row: nil)
        }
    }

    /// Two at once, as in L2.
    private static let concurrentParts = 2

    /// Every part of the copy, for a mention of a name that went and for a number that leads elsewhere now.
    private func searchCopy() async throws(CancellationError) {
        let moved = targets.flatMap { $0.isIdentity ? nil : $0 }
        guard !removedTexts.isEmpty || moved != nil else { return }
        let search = CopyMentions(
            source: old.searched, copy: new.searched, workbook: old.mainPart, graph: new.graph,
            limits: old.limits)
        let texts = removedTexts
        let positions = Set(removed.names.map { Int($0) })
        var jobs: [(part: PartName, content: CopyMentions.Content, run: @Sendable () -> Outcome)] = []
        for part in new.package.index.parts {
            let content = search.content(of: part)
            switch content {
            case .other: continue
            case .relationships, .macros, .queries, .controls: if texts.isEmpty { continue }
            case .formulas: break
            }
            if content != .relationships { names.partsSearched += 1 }
            let own = numbersCompared.contains(part.asciiLowercased) ? nil : moved
            jobs.append(
                (
                    part, content,
                    {
                        do throws(SheetFormError) {
                            return .success(
                                try search.read(
                                    part, names: texts, targets: own, positions: positions,
                                    limit: BookComparisonResult.listLimit))
                        } catch {
                            return .failure(error)
                        }
                    }
                ))
        }
        try await perform(jobs.map { ($0.part, $0.content, $0.run) })
        guard calls.contains(.address), !texts.isEmpty else { return }
        // the text of a cell may be the address
        try await perform(
            jobs.filter { $0.content == .formulas }.map { job in
                (
                    job.part, job.content,
                    {
                        do throws(SheetFormError) {
                            let found = try search.readCells(
                                job.part, names: texts, limit: BookComparisonResult.listLimit)
                            return .success(.read(found, leadsElsewhere: false))
                        } catch {
                            return .failure(error)
                        }
                    }
                )
            })
    }

    private typealias Outcome = Result<CopyMentions.Reading, SheetFormError>

    private func perform(
        _ jobs: [(part: PartName, content: CopyMentions.Content, run: @Sendable () -> Outcome)]
    ) async throws(CancellationError) {
        await withTaskGroup(of: (Int, Outcome).self) { group in
            var next = 0
            func start() {
                guard next < jobs.count, !Task.isCancelled else { return }
                let (index, run) = (next, jobs[next].run)
                next += 1
                group.addTask { (index, run()) }
            }
            for _ in 0..<Self.concurrentParts { start() }
            // noted in the order of the parts, so that one pair of books gives one report
            var early: [Int: Outcome] = [:]
            var due = 0
            while let (index, outcome) = await group.next() {
                early[index] = outcome
                while let outcome = early.removeValue(forKey: due) {
                    note(jobs[due].part, jobs[due].content, outcome)
                    due += 1
                }
                start()
            }
        }
        try checkCancellation()
    }

    private func note(
        _ part: PartName, _ content: CopyMentions.Content, _ outcome: Result<CopyMentions.Reading, SheetFormError>
    ) {
        switch outcome {
        case .success(.read(let found, let leadsElsewhere)):
            note(found.calls, in: part)
            for hash in found.hashes.sorted() {
                if mentioned[hash] != nil { continue }
                if mentioned.count < BookComparisonResult.listLimit {
                    mentioned[hash] = part
                } else {
                    names.differencesGoOn = true
                }
            }
            if found.isFull { names.differencesGoOn = true }
            guard leadsElsewhere else { return }
            if new.worksheets.contains(part.asciiLowercased) {
                sheetDifferences.insert(L2Difference(part: part, check: .linkTargets))
            } else {
                differs(part, .linkTargets)
            }
        case .success(.unreadable(let sourceReads)):
            // what is dead or leads to another book works for no code, readable or not
            guard sourceReads || kinds.hasLive else { return }
            unreadable.insert(
                BookUnreadablePart(part: part, side: .copy, reason: content == .macros ? .macros : .queries))
        case .failure:
            guard !unreadable.contains(where: { $0.part.asciiLowercased == part.asciiLowercased }) else { return }
            unreadable.insert(BookUnreadablePart(part: part, side: .copy, reason: .unclear))
        }
    }

    private func note(_ found: L2Calls, in part: PartName) {
        calls.formUnion(found)
        // it may call any of them, or none
        if found.contains(.indirect), kinds.hasMoreThanError {
            unreadable.insert(BookUnreadablePart(part: part, side: .copy, reason: .unclear))
        }
        if found.contains(.list), kinds.hasLive, listReader == nil { listReader = part }
    }

    /// Reads the texts of what went. Only here are names more than hashes.
    func list(from source: PreflightResult) throws(CancellationError) {
        guard !removed.names.isEmpty || !removed.links.isEmpty else { return }
        names.linkCount = removed.links.count
        var unnamed = Set(mentioned.values)
        if let listReader { unnamed.insert(listReader) }
        do throws(PartReadError) {
            try removed.read(from: source) { row in
                switch row {
                case .name(let name, _):
                    names.counts[name.group, default: 0] += 1
                    if names.removed.count < BookComparisonResult.listLimit {
                        names.removed.append(
                            RemovedName(
                                index: name.index, name: Self.clipped(name.name), sheet: name.sheet, group: name.group,
                                isHidden: name.isHidden))
                    }
                    if kinds.reserved.contains(Int(name.index)) {
                        if names.differences.count < BookComparisonResult.listLimit {
                            names.differences.insert(
                                BookNameDifference(
                                    kind: .reserved, name: Self.clipped(name.name), sheet: name.sheet,
                                    part: old.mainPart))
                        } else {
                            names.differencesGoOn = true
                        }
                    }
                    var part = mentioned.isEmpty ? nil : mentioned[RemovedNames.hash(of: name.name.value)]
                    if name.group == .ordinary || name.group == .hidden { part = part ?? listReader }
                    guard let part else { return }
                    unnamed.remove(part)
                    // several sheets may each have one of this text
                    if names.differences.count < BookComparisonResult.listLimit {
                        names.differences.insert(
                            BookNameDifference(
                                kind: .used, name: Self.clipped(name.name), sheet: name.sheet, part: part))
                    } else {
                        names.differencesGoOn = true
                    }
                case .link(let link):
                    if names.links.count < BookComparisonResult.listLimit { names.links.append(link) }
                }
            }
        } catch {
            unreadable.insert(BookUnreadablePart(part: old.mainPart, side: .source, reason: reason(error)))
        }
        try checkCancellation()
        // whatever the list says, a mention is a difference
        if names.differences.isEmpty { for part in unnamed { differs(part, .changed) } }
    }

    /// Excel accepts 255 characters; the file with the full list has all of them.
    private static func clipped(_ name: SensitiveText) -> SensitiveText {
        guard name.value.utf8.count > 1_024 else { return name }
        return SensitiveText(
            value: String(name.value.unicodeScalars.prefix(255)) + "…", sensitivity: name.sensitivity)
    }

    // MARK: parts that go on purpose

    /// A part the copy lacks and may lack (`RemovablePart`), with every relationship to it gone too.
    private func findExpected(_ parts: [PartName]) {
        for part in parts where part.relationshipsSource == nil && !new.has(part) {
            guard
                let kind = RemovablePart.kind(
                    of: part, in: old.graph, package: old.package, witness: sourceNames, limits: old.limits),
                isUnrelated(part)
            else { continue }
            expectedParts.insert(part.asciiLowercased)
            expected.insert(BookExpectedAbsence(part: part, kind: kind))
        }
    }

    /// The copy has none of the relationships that led to the part.
    private func isUnrelated(_ part: PartName) -> Bool {
        old.graph.incoming(to: part).allSatisfy { relationship in
            !new.graph.hasRelationship(from: relationship.source, id: relationship.id)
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
            if before.map(Self.key) != after.map(Self.key) || !hasSameIncomplete(rels) { differs(rels, .relationships) }
        }
    }

    /// A relationship without `Id` or `Target` is in no graph: the lists that hold one are compared by their bytes.
    private func hasSameIncomplete(_ rels: PartName) -> Bool {
        let (before, after) = (
            IncompleteRelationships.read(rels, in: old.package, limits: old.limits),
            IncompleteRelationships.read(rels, in: new.package, limits: old.limits)
        )
        return before == after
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
        /// The same bytes, or every format is proven to be what it was: then a sheet with the same bytes looks the
        /// same, whatever they mean.
        let areSame: Bool
    }

    /// Design 5.2, 4.5. False: the copy is not the source without some styles, and the bytes decide. One that is in use
    /// is a difference, but the formats of cells are proven to be the same all the same.
    private func matchStyles(_ part: PartName, _ twin: PartName) async throws(CancellationError) -> Bool {
        let removal: L2StyleRemoval
        do throws(SheetFormError) {
            let before = try L2StyleSheet.read(try stream(part, old), limits: old.limits)
            let after = try L2StyleSheet.read(try stream(twin, new), limits: old.limits)
            // only unused names gone, or some merged too: the second rule takes what the first does not
            guard let found = before.removal(in: after) ?? before.removal(in: after, merging: true) else {
                return false
            }
            removal = found
        } catch {
            try checkCancellation()
            return false
        }
        let answer: L2StyleMentions.Answer
        do throws(L2Error) {
            answer = try await L2StyleMentions(
                old.package, contentTypes: old.graph.contentTypes, limits: old.limits
            ).search(for: removal)
        } catch {
            throw CancellationError()
        }
        // a formula of Excel 4 may tell the name of the style of a cell, and a merge changes it
        if answer.isUsed || answer.asksStyleName && removal.moved > 0 {
            differs(part, .changed)
        } else {
            removedStyles = removal.names - removal.moved
            mergedStyles = removal.moved
        }
        for part in answer.unreadable {
            unreadable.insert(BookUnreadablePart(part: part, side: .source, reason: .unclear))
        }
        matchedStyles = part.asciiLowercased
        return true
    }

    private func stylesOfBoth() async throws(CancellationError) -> Styles {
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
            let found = try digest(second, in: new, .copy)
            if expected != nil, found != nil, expected != found, first.asciiLowercased == second.asciiLowercased,
                try await matchStyles(first, second)
            {
                areSame = true
            } else {
                areSame = expected != nil && found == expected
            }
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
            if before != after || !styles.areSame {
                numbersCompared.insert(twin.asciiLowercased)
                try await compareSheet(part, twin, styles)
            }
            return
        }
        guard before != after else { return }
        numbersCompared.insert(twin.asciiLowercased)
        let content = try contentWithOldNumbers(twin) ?? Array(after)
        if content == Array(before) { return }
        // a chart sheet without its printer settings: the same bytes but for the reference
        if !removed.isEmpty, try matchesWithout(removed, part, content) { return }
        differs(part, .changed)
    }

    /// The digest of a part of the copy with the numbers of links read back; nil: they are the same, or it cannot be.
    private func contentWithOldNumbers(_ part: PartName) throws(CancellationError) -> [UInt8]? {
        guard let targets, !targets.isIdentity, part.relationshipsSource == nil,
            CopyMentions(
                source: old.package, copy: new.package, workbook: old.mainPart, graph: new.graph,
                limits: old.limits
            ).content(of: part) == .formulas
        else { return nil }
        do throws(SheetFormError) {
            return try LinkedPart.digest(try stream(part, new), targets: targets, limits: old.limits)
        } catch {
            try checkCancellation()
            return nil
        }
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
                sourceStyles: before, copyStyles: after, related: related, edit: nil, targets: targets,
                limits: old.limits)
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
        _ ids: Set<String>, _ part: PartName, _ content: [UInt8]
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
        return try digest(part, in: old, .source, of: SplicedSource(second, ranges: ranges)).map(Array.init) == content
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
