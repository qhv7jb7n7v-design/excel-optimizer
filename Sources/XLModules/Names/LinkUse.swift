// The names and the links of a workbook together: what NAME-001 and LINK-001 may offer, why not, and the graph their
// plans are made from (design 4.2, 3 and 4.2; ADR-0013).

import XLCore
import XLPackage

struct BookUse: Sendable {
    /// Why neither operation may be offered, whatever the names are. What stands in the way of any copy (a part
    /// without a content type, a broken relationship) is `FormatPolicy.writeBlockers`.
    enum Obstacle: String, Sendable, CaseIterable {
        /// The journal of a shared workbook holds names and numbers of links.
        case sharedWorkbookHistory
        /// See `unreadable`.
        case unreadablePart
        /// An `externalReference` without its part, or with one that is no external link.
        case linkListBroken
        /// More than `NameUse.limit`.
        case tooManyNames
        /// More than `LinkUse.limit`.
        case tooManyLinks
        /// The unused names mention each other more often than `BookUse.mentionLimit`.
        case tooManyMentions
    }

    /// What the search cannot see; the operations are offered with it.
    enum Warning: String, Sendable, CaseIterable {
        case indirect, vba, vbaUnreadable, powerQuery, activeXBinary
    }

    /// A graph past it would take more than 16 MB: names of one text on hundreds of sheets that mention each other.
    static let mentionLimit = 4_000_000

    let workbook: PartName
    /// Empty when the names cannot be read.
    let table: NameTable
    /// nil: not decided, there is an obstacle.
    let names: NameUse?
    /// Empty with an obstacle.
    let obstacles: [Obstacle]
    let warnings: [Warning]
    /// The parts behind `unreadablePart`, sorted.
    let unreadable: [PartName]
    /// `externalReference` elements.
    let linkCount: Int
    /// Links that stay because other parts of the package hang on them alone, in the order of the workbook.
    var linksWithParts: [PartName] = []
    /// What the changes of the operations carry; nil: nothing may be offered.
    let basis: BookBasis?

    /// Unused names by group.
    var unused: [NameGroup: Int] {
        (basis?.candidates ?? []).reduce(into: [:]) { $0[$1.group, default: 0] += 1 }
    }

    /// One reading per workbook, shared by the analyzer and both operations. nil: the workbook has neither names nor
    /// links, or it is an .xlsb.
    static func load(from package: any ReadOnlyPackage, context: AnalysisContext) async throws -> BookUse? {
        try await context.memo.value(for: MemoKey<BookUse?>("NAME.use")) {
            try await read(package, context)
        }
    }

    private static func read(_ package: any ReadOnlyPackage, _ context: AnalysisContext) async throws -> BookUse? {
        guard context.format.kind != .xlsb,
            let root = context.graph.relationships(from: nil).first(where: { $0.kind == .officeDocument }),
            case .part(let workbook) = root.target
        else { return nil }

        func refused(
            _ obstacle: Obstacle, _ table: NameTable? = nil, unreadable: PartName? = nil, links: Int = 0
        ) -> BookUse {
            BookUse(
                workbook: workbook, table: table ?? NameTable.Builder().finished(), names: nil,
                obstacles: [obstacle], warnings: [], unreadable: unreadable.map { [$0] } ?? [], linkCount: links,
                basis: nil)
        }
        let table: NameTable
        let blocking: [UInt32]
        do {
            let names = try await WorkbookNames.load(from: package, context: context)
            (table, blocking) = (names.table, names.blocking)
        } catch let error as PartReadError {
            switch error {
            case .io: throw error
            case .limitExceeded(.items): return refused(.tooManyNames)
            default: return refused(.unreadablePart, unreadable: workbook)
            }
        } catch is AnalysisMemoError {
            return refused(.unreadablePart, unreadable: workbook)
        }
        let search = try await WordSearch.load(from: package, context: context)
        guard !search.isEmpty else { return nil }
        if table.count > NameUse.limit { return refused(.tooManyNames, table) }

        var (mentions, main) = try await UseScanner.scan(search, workbook: workbook, from: package, context: context)
        var obstacles: Set<Obstacle> = []
        if context.graph.relationships.contains(where: { $0.kind.rawValue == "revisionHeaders" })
            || mentions.hasHistory
        {
            obstacles.insert(.sharedWorkbookHistory)
        }
        var unreadable = mentions.unreadable
        // both readings must have met the same names
        if let main, main.bodies.count != table.count { unreadable.append(workbook) }
        let linkCount = main?.linkCount ?? 0
        if linkCount > Int(LinkUse.limit) { obstacles.insert(.tooManyLinks) }

        guard let overrides = try ContentTypeOverrides.read(package, limits: context.limits) else {
            return refused(.unreadablePart, table, unreadable: .contentTypes, links: linkCount)
        }
        var bookLinks: [BookLink] = []
        for (position, id) in (main?.links ?? []).enumerated() {
            guard
                let link = link(
                    id, number: UInt32(clamping: position + 1), workbook, mentions, overrides, context)
            else {
                obstacles.insert(.linkListBroken)
                break
            }
            bookLinks.append(link)
        }
        // a link that is not in the list: it may have lost its place there
        if main != nil, linkCount <= Int(LinkUse.limit),
            !mentions.linkParts.isSubset(of: Set(bookLinks.map(\.part)))
        {
            obstacles.insert(.linkListBroken)
        }
        if !unreadable.isEmpty { obstacles.insert(.unreadablePart) }

        var names: NameUse?
        var basis: BookBasis?
        var linksWithParts: [PartName] = []
        if obstacles.isEmpty, let main {
            var use = NameUse.decide(table, main.bodies, mentions)
            if use.readsAddresses {
                let cells = try await CellTexts.read(
                    table, in: mentions.cellParts, from: package, context: context)
                mentions.cells = cells.texts
                unreadable += cells.unreadable
                use = NameUse.decide(table, main.bodies, mentions)
            }
            guard unreadable.isEmpty else {
                return refused(.unreadablePart, table, unreadable: unreadable[0], links: linkCount)
            }
            names = use
            if let candidates = candidates(table, use, main.bodies) {
                var links = held(bookLinks, by: use, main.bodies)
                linksWithParts = hold(&links, thatLeadToParts: mentions.linkParts, context.graph)
                basis = BookBasis(
                    workbook: workbook, names: table.count, candidates: candidates,
                    links: links,
                    places: places(mentions.places, workbook, use, main.bodies), blockingNames: blocking)
            } else {
                obstacles.insert(.tooManyMentions)
            }
        }
        let warnings: [(Warning, Bool)] = [
            (.indirect, names?.isIndirect ?? mentions.computesIndirect), (.vba, mentions.hasMacros),
            (.vbaUnreadable, mentions.macrosAreUnreadable), (.powerQuery, mentions.hasQueries),
            (.activeXBinary, mentions.hasBinaryControls),
        ]
        return BookUse(
            workbook: workbook, table: table, names: names, obstacles: Obstacle.allCases.filter(obstacles.contains),
            warnings: warnings.filter(\.1).map(\.0), unreadable: Set(unreadable).sorted(), linkCount: linkCount,
            linksWithParts: linksWithParts, basis: basis)
    }

    // MARK: links

    /// nil: the list of links is broken.
    private static func link(
        _ id: String?, number: UInt32, _ workbook: PartName, _ mentions: BookMentions, _ overrides: [String: Int],
        _ context: AnalysisContext
    ) -> BookLink? {
        guard let id, let relationship = context.graph.relationship(from: workbook, id: id),
            relationship.kind.rawValue == "externalLink", case .part(let part) = relationship.target,
            mentions.linkParts.contains(part)
        else { return nil }
        // the plan cuts one `Relationship` and one `Override` by the part, so there must be exactly one of each
        // and none for its `.rels`: the plan would leave an `Override` without a part, and L1 would refuse the copy
        let isShared =
            context.graph.incoming(to: part).count != 1 || overrides[part.asciiLowercased] != 1
            || overrides[part.relationshipsPart.asciiLowercased] != nil
        return BookLink(
            part: part, relationship: id,
            hasRelationships: context.index.entry(for: part.relationshipsPart)?.part != nil,
            isHeld: isShared || mentions.held.contains(number), isMovable: !mentions.fixed.contains(number))
    }

    /// Holds the free links that lead to a part nothing else leads to, and returns them. The link gone, L1 would find
    /// that part an orphan and refuse the copy, and nobody has said that the part may go too.
    private static func hold(
        _ links: inout [BookLink], thatLeadToParts linkParts: Set<PartName>, _ graph: PackageGraph
    ) -> [PartName] {
        let keys = Set(linkParts.map(\.asciiLowercased))
        func targets(of part: PartName?) -> [PartName] {
            graph.relationships(from: part).compactMap(\.target.partName)
        }
        let leading = links.indices.filter { !links[$0].isHeld && !targets(of: links[$0].part).isEmpty }
        guard !leading.isEmpty else { return [] }
        // what the package leads to without its links
        var rest = keys
        var waiting = targets(of: nil)
        while let part = waiting.popLast() {
            if rest.insert(part.asciiLowercased).inserted { waiting += targets(of: part) }
        }
        var kept: [PartName] = []
        for index in leading {
            let link = links[index]
            guard targets(of: link.part).contains(where: { !rest.contains($0.asciiLowercased) }) else { continue }
            links[index] = BookLink(
                part: link.part, relationship: link.relationship, hasRelationships: link.hasRelationships,
                isHeld: true, isMovable: link.isMovable)
            kept.append(link.part)
        }
        return kept
    }

    /// With the numbers in bodies of names in use, which stay whatever is selected.
    private static func held(_ links: [BookLink], by use: NameUse, _ bodies: NameBodies) -> [BookLink] {
        var held: Set<UInt32> = []
        for (name, reason) in use.reasons.enumerated() where reason != nil {
            for number in bodies.numbers(of: name) { held.insert(number.number) }
        }
        return links.enumerated().map { position, link in
            BookLink(
                part: link.part, relationship: link.relationship, hasRelationships: link.hasRelationships,
                isHeld: link.isHeld || held.contains(UInt32(position + 1)), isMovable: link.isMovable)
        }
    }

    // MARK: the graph

    /// nil: past `mentionLimit`.
    private static func candidates(_ table: NameTable, _ use: NameUse, _ bodies: NameBodies) -> [NameCandidate]? {
        let unused = NamesByText(table) { use.reasons[$0] == nil }
        var mentions = 0
        var result: [NameCandidate] = []
        for name in 0..<table.count where use.reasons[name] == nil {
            var mentioned: [UInt32] = []
            for text in bodies.texts(of: name) {
                mentions += unused[Int(text)].count
                guard mentions <= mentionLimit else { return nil }
                mentioned += unused[Int(text)].filter { $0 != name }
            }
            let numbers = bodies.numbers(of: name)
            result.append(
                NameCandidate(
                    index: UInt32(name), group: table.listing(of: name), names: mentioned.sorted(),
                    holds: numbers.map(\.number), numbers: counts(numbers)))
        }
        return result
    }

    private static func places(
        _ places: [NumberedPart], _ workbook: PartName, _ use: NameUse, _ bodies: NameBodies
    ) -> [NumberedPart] {
        var inNames: [UInt32: UInt32] = [:]
        for (name, reason) in use.reasons.enumerated() where reason != nil {
            for number in bodies.numbers(of: name) { inNames[number.number, default: 0] += number.count }
        }
        let numbers = inNames.sorted { $0.key < $1.key }.map { NameBodies.Number(number: $0.key, count: $0.value) }
        let own = counts(numbers[...])
        guard !own.isEmpty else { return places }
        return (places + [NumberedPart(part: workbook, isSheet: false, counts: own)]).sorted { $0.part < $1.part }
    }

    private static func counts(_ numbers: ArraySlice<NameBodies.Number>) -> [LinkCount] {
        numbers.filter { $0.count > 0 }.map { LinkCount(number: $0.number, count: Int($0.count)) }
    }
}
