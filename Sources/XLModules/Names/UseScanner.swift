// Where a workbook may use its names and external links outside the cells of its sheets (design 4.2, 4.2; NAME-001,
// 2.2–2.3 and 2.6): the other XML and VML parts, the workbook itself, hyperlinks kept as relationships, queries and
// macros. Every doubt goes one way: the name or the link stays. No text of a query or a macro leaves this file.

import Foundation
import XLCore
import XLPackage

/// Everything outside the bodies of the names that may use a name or a link.
struct BookMentions: Sendable {
    /// Bits by the number of a text in `NameTable`.
    struct Texts: Sendable, Equatable {
        private(set) var bits: [UInt64]

        init(count: Int) { bits = [UInt64](repeating: 0, count: (count + 63) >> 6) }

        func contains(_ text: Int) -> Bool { bits[text >> 6] & 1 << UInt64(text & 63) != 0 }
        mutating func insert(_ text: Int) { bits[text >> 6] |= 1 << UInt64(text & 63) }
        mutating func formUnion(_ other: TextSet) { other.visit { insert($0) } }
    }

    /// Sheets, other parts, addresses of hyperlinks.
    var parts: Texts
    /// Texts of cells that a computed address may be made of: `CellTexts`, read only when there is such an address.
    var cells: Texts
    var queries: Texts
    var macros: Texts
    /// The names of ranges that queries fill.
    var queryTables: Texts
    /// `customWorkbookView/@guid` as names spell it: `xxxxxxxx_xxxx_…` in lower case.
    var views: Set<String> = []

    var held: Set<UInt32> = []
    var fixed: Set<UInt32> = []
    /// Without the workbook: which of its numbers move is known when the unused names are.
    var places: [NumberedPart] = []
    /// `INDIRECT` with an address that is not one text constant.
    var computesIndirect = false
    /// The same of `HYPERLINK`.
    var computesAddress = false

    var hasQueries = false
    /// A query reads the list of all names, or some query cannot be read.
    var readsNameList = false
    var hasMacros = false
    var macrosAreUnreadable = false
    var hasBinaryControls = false
    /// Parts that may use a name and cannot be read. Sorted.
    var unreadable: [PartName] = []
    /// The parts that are what an external link leads to, by their own root.
    var linkParts: Set<PartName> = []
    /// A part of the journal of a shared workbook, by its own root.
    var hasHistory = false
    /// Parts besides the sheets of the workbook that hold texts of cells, by their own root: the relationship to them
    /// may be wrong.
    var cellParts: [PartName] = []

    init(texts: Int) {
        parts = Texts(count: texts)
        cells = parts
        queries = parts
        macros = parts
        queryTables = parts
    }

    fileprivate mutating func add(_ use: WordUse) {
        parts.formUnion(use.texts)
        held.formUnion(use.links.held)
        fixed.formUnion(use.links.fixed)
        if use.computesIndirect { computesIndirect = true }
        if use.computesAddress { computesAddress = true }
    }
}

/// The main part: its links and the bodies of its names, with what else it mentions.
struct WorkbookUse: Sendable {
    /// `r:id` of the `externalReference` elements in order, up to `LinkUse.limit` of them.
    var links: [String?] = []
    var linkCount = 0
    var bodies = NameBodies()
    var views: Set<String> = []
    /// Numbers in bodies that stand where they cannot be edited. They hold a link only while the name stays.
    var fixed: Set<UInt32> = []
    /// A name or a link outside its list: its number in the order cannot be relied on.
    var isStrange = false
}

enum UseScanner {
    /// Roots of parts without names: strings, formats, notes, saved data, properties (NAME-001, end of 2.2).
    static let silentRoots =
        ["sst", "styleSheet", "calcChain", "comments", "pivotCacheRecords", "externalLink"].map {
            XMLName(.spreadsheetML, $0)
        } + [
            XMLName(.drawingML, "theme"), XMLName(.threadedComments, "ThreadedComments"),
            XMLName(.threadedComments, "personList"),
        ] + propertyRoots

    /// Of those the check of a copy reads these to their end, so an operation that could not is not offered.
    static let propertyRoots = [
        XMLName(.coreProperties, "coreProperties"), XMLName(.extendedProperties, "Properties"),
    ]

    static func scan(
        _ search: WordSearch, workbook: PartName, from package: any ReadOnlyPackage, context: AnalysisContext
    ) async throws -> (mentions: BookMentions, workbook: WorkbookUse?) {
        var mentions = BookMentions(texts: search.names?.textCount ?? 0)
        try await addSheets(to: &mentions, package, context)

        let sheets = Set(worksheets(context))
        let kinds = MentionParts(package, context)
        var others: [PartName] = []
        var data: Set<PartName> = []
        var binary: [PartName] = []
        for part in context.index.parts where part != workbook && !sheets.contains(part) {
            try Task.checkCancellation()
            guard let reading = try kinds.reading(of: part) else { continue }
            guard reading != .binary else {
                binary.append(part)
                continue
            }
            others.append(part)
            if reading == .data { data.insert(part) }
        }
        let ofUser = data
        let limits = context.limits
        let reads = try await forEachPart(others, width: limits.maxConcurrentPartReads) { part in
            try read(part, package) {
                try PartPass.read(part, of: package, limits: limits, search: search, isData: ofUser.contains(part)).use
            }
        }
        for (part, read) in zip(others, reads) {
            guard let read else {
                mentions.unreadable.append(part)
                continue
            }
            if read.isHistory { mentions.hasHistory = true }
            if read.isLinkPart { mentions.linkParts.insert(part) }
            if read.holdsCells { mentions.cellParts.append(part) }
            for use in read.words { mentions.add(use) }
            for text in read.queryTables { mentions.queryTables.insert(text) }
            let counts = read.words.flatMap(\.links.counts)
            if !counts.isEmpty { mentions.places.append(NumberedPart(part: part, isSheet: false, counts: counts)) }
        }

        var main: WorkbookUse?
        let book = try read(workbook, package) {
            try PartPass.read(
                workbook, of: package, limits: limits, search: search, isWorkbook: true,
                macroSheets: macroSheets(context))
        }
        // the names and the links are cut there, so it has to be in UTF-8
        if let book, book.knowsBytes, !book.workbook.isStrange {
            for use in book.use.words { mentions.add(use) }
            mentions.fixed.formUnion(book.workbook.fixed)
            mentions.views = book.workbook.views
            main = book.workbook
        } else {
            mentions.unreadable.append(workbook)
        }

        try addLocations(to: &mentions, search, package, context)
        if let names = search.names {
            try addQueries(to: &mentions, names, package, context, others)
            try addMacros(to: &mentions, names, package, context)
        }
        let controls = controls(context)
        mentions.hasBinaryControls = !controls.isEmpty
        if let names = search.names {
            let rest = Set(binary).subtracting(controls).subtracting(projects(context)).sorted()
            try addBinary(to: &mentions, names, controls: controls, others: rest, kinds, package, context)
        }
        mentions.unreadable.sort()
        mentions.places.sort { $0.part < $1.part }
        return (mentions, main)
    }

    /// nil: the part cannot be read. Throws `PartReadError.io` and `CancellationError` only.
    static func read<Value>(
        _ part: PartName, _ package: any ReadOnlyPackage, _ body: () throws -> Value
    ) throws -> Value? {
        do {
            return try body()
        } catch let error as PartReadError {
            if case .io = error { throw error }
            return nil
        }
    }

    // MARK: sheets

    /// The keys of their titles. The type of the relationship says it, or that of the part: in a damaged workbook
    /// either can be wrong, and the directory gives no part behind a relationship it does not know.
    private static func macroSheets(_ context: AnalysisContext) -> Set<[UInt8]> {
        var typed: Set<String> = []
        for relationship in context.format.mainPart.map(context.graph.relationships(from:)) ?? [] {
            guard case .part(let part) = relationship.target,
                let type = context.graph.contentTypes.contentType(of: part)?.lowercased()
            else { continue }
            if type.hasPrefix("application/vnd.ms-excel.macrosheet")
                || type.hasPrefix("application/vnd.ms-excel.intlmacrosheet")
            {
                typed.insert(relationship.id)
            }
        }
        return Set(
            context.sheets.entries.compactMap { entry in
                guard
                    entry.kind == .macrosheet || entry.kind == .intlMacrosheet
                        || entry.relationshipId.map(typed.contains) == true,
                    case .value(let title) = entry.name
                else { return nil }
                return NameKey.of(title.value)
            })
    }

    static func worksheets(_ context: AnalysisContext) -> [PartName] {
        var seen: Set<PartName> = []
        return context.sheets.entries.compactMap { entry in
            guard entry.kind == .worksheet, let part = entry.part, seen.insert(part).inserted else { return nil }
            return part
        }
    }

    /// From the one reading of the sheets (`SheetScanner`).
    private static func addSheets(
        to mentions: inout BookMentions, _ package: any ReadOnlyPackage, _ context: AnalysisContext
    ) async throws {
        let sheets = worksheets(context)
        let uses = try await forEachPart(sheets, width: context.limits.maxConcurrentPartReads) { part -> WordUse? in
            do {
                return try await SheetScanner.scan(part, of: package, context: context).words
            } catch let error as PartReadError {
                if case .io = error { throw error }
            } catch is AnalysisMemoError {
            }
            return nil
        }
        for (part, use) in zip(sheets, uses) {
            // the search is not empty, so nil says that the sheet was not read to its end
            guard let use else {
                mentions.unreadable.append(part)
                continue
            }
            mentions.add(use)
            if !use.links.counts.isEmpty {
                mentions.places.append(NumberedPart(part: part, isSheet: true, counts: use.links.counts))
            }
        }
    }

    // MARK: other parts

    /// `Target="#Name"` of any relationship except those of the links: a "#" in the path of another book is no name.
    private static func addLocations(
        to mentions: inout BookMentions, _ search: WordSearch, _ package: any ReadOnlyPackage,
        _ context: AnalysisContext
    ) throws {
        let collector = WordCollector(search)
        var withFragments: Set<PartName> = []
        func add(_ address: String) {
            guard let hash = address.firstIndex(of: "#") else { return }
            let location = String(address[address.index(after: hash)...])
            collector.other(location)
            if location.contains("%"), let decoded = location.removingPercentEncoding { collector.other(decoded) }
        }
        for relationship in context.graph.relationships {
            if let source = relationship.source, mentions.linkParts.contains(source) { continue }
            switch relationship.target {
            case .external(let address): add(address)
            case .part(let part), .missingPart(let part): add(part.rawValue)
            case .fragment:
                withFragments.insert(relationship.source.map(\.relationshipsPart) ?? .rootRelationships)
            }
        }
        // the graph does not keep their text
        for part in withFragments.sorted() {
            guard let entry = context.index.entry(for: part)?.part else { continue }
            let vocabulary = XMLVocabulary([XMLName(nil, "Target")])
            let target = vocabulary.id(of: XMLName(nil, "Target"))
            let handler = ElementStream(vocabulary: vocabulary) { _, element in
                if let target, let address = element.attribute(target) { add(address) }
                return .proceed
            }
            let summary = try read(entry, package) {
                try readXML(
                    package.stream(entry), vocabulary: vocabulary, limits: context.limits, handler: handler)
            }
            if summary == nil { mentions.unreadable.append(entry) }
        }
        mentions.add(collector.finish())
    }

    // MARK: queries and macros

    private static func addQueries(
        to mentions: inout BookMentions, _ names: NameTable, _ package: any ReadOnlyPackage,
        _ context: AnalysisContext, _ others: [PartName]
    ) throws {
        let collector = WordCollector(WordSearch(names: names, hasLinks: false))
        // whatever they are called there. Another program may keep them outside `customXml`, and the relationship to
        // them may be lost: the root of every part tells
        let linked = Set(
            context.graph.relationships.compactMap { relationship -> PartName? in
                guard relationship.kind.rawValue == "customXml", case .part(let part) = relationship.target else {
                    return nil
                }
                return part
            })
        for part in linked.union(others).sorted() {
            try Task.checkCancellation()
            switch MashupReader.read(part, in: package, limits: context.limits, budget: context.budget) {
            case .absent: break
            case .queries(let queries):
                mentions.hasQueries = true
                if queries.readsWholeNameList { mentions.readsNameList = true }
                collector.other(queries.text)
            case .unreadable(let defect):
                if defect == .cancelled { throw CancellationError() }
                mentions.hasQueries = true
                mentions.readsNameList = true
            }
        }
        mentions.queries.formUnion(collector.finish().texts)
    }

    /// The macros of the workbook by the name, the type or the relationship.
    private static func projects(_ context: AnalysisContext) -> Set<PartName> {
        let projects = Set(
            context.index.parts.filter {
                $0.asciiLowercased.hasSuffix("/vbaproject.bin")
                    || context.graph.contentTypes.contentType(of: $0)?.lowercased()
                        == "application/vnd.ms-office.vbaproject"
            })
        return projects.union(
            context.graph.relationships.compactMap {
                $0.kind.rawValue == "ms:vbaProject" ? $0.target.partName : nil
            })
    }

    private static func addMacros(
        to mentions: inout BookMentions, _ names: NameTable, _ package: any ReadOnlyPackage,
        _ context: AnalysisContext
    ) throws {
        let projects = projects(context)
        for relationship in context.graph.relationships where relationship.kind.rawValue == "ms:vbaProject" {
            mentions.hasMacros = true
            if relationship.target.partName == nil { mentions.macrosAreUnreadable = true }
        }
        guard !projects.isEmpty else { return }
        mentions.hasMacros = true
        for part in projects.sorted() {
            switch VBAReader.read(part, in: package, limits: context.limits) {
            case .project(let project): try add(project, to: &mentions, names)
            case .unreadable(let defect):
                if defect == .cancelled { throw CancellationError() }
                mentions.macrosAreUnreadable = true
            }
        }
    }

    private static func add(_ project: VBAProject, to mentions: inout BookMentions, _ names: NameTable) throws {
        let collector = WordCollector(WordSearch(names: names, hasLinks: false))
        for module in project.modules { collector.other(module) }
        mentions.macros.formUnion(collector.finish().texts)
        guard project.hasForms else { return }
        let keys = (0..<names.textCount).map { String(decoding: names.key(ofText: $0), as: UTF8.self) }
        let fold = { (text: String) in String(decoding: NameKey.ofBinary(text), as: UTF8.self) }
        guard let found = project.mentionedInForms(keys, fold: fold) else { throw CancellationError() }
        for (text, isFound) in found.enumerated() where isFound { mentions.macros.insert(text) }
    }

    /// The saved state of a control, by the name `activeXN.bin`, the content type or the relationship.
    private static func controls(_ context: AnalysisContext) -> [PartName] {
        let linked = Set(
            context.graph.relationships.compactMap { relationship in
                relationship.kind.rawValue == "ms:activeXControlBinary" ? relationship.target.partName : nil
            })
        return context.index.parts.filter { part in
            if linked.contains(part)
                || context.graph.contentTypes.contentType(of: part)?.lowercased() == "application/vnd.ms-office.activex"
            {
                return true
            }
            let name = part.asciiLowercased
            guard let start = name.range(of: "activex", options: .backwards), name.hasSuffix(".bin") else {
                return false
            }
            return name[start.upperBound...].dropLast(4).allSatisfy { $0.isASCII && $0.isNumber }
        }
    }

    /// Controls and parts nothing is known of: searched as the designer of a form.
    private static func addBinary(
        to mentions: inout BookMentions, _ names: NameTable, controls: [PartName], others: [PartName],
        _ kinds: MentionParts, _ package: any ReadOnlyPackage, _ context: AnalysisContext
    ) throws {
        guard !controls.isEmpty || !others.isEmpty else { return }
        var search = ControlSearch(names)
        for part in controls {
            let isRead = try read(part, package) { try search.look(in: package.stream(part)) }
            if isRead != true { mentions.unreadable.append(part) }
        }
        for part in others {
            if let head = try kinds.head(of: part), KnownBytes.isCompoundFile(head) {
                switch VBAReader.read(part, in: package, limits: context.limits) {
                case .project(let project):
                    mentions.hasMacros = true
                    try add(project, to: &mentions, names)
                    continue
                case .unreadable(let defect):
                    if defect == .cancelled { throw CancellationError() }
                }
                // so large it is a document of another program, and those are common
                if let size = context.index.entry(for: part)?.uncompressedSize, size > ControlSearch.maxBytes {
                    continue
                }
            }
            let isRead = try read(part, package) { try search.look(in: package.stream(part)) }
            if isRead != true { mentions.unreadable.append(part) }
        }
        for text in search.found { mentions.macros.insert(text) }
    }
}

// MARK: - one part

/// What one part other than a sheet mentions.
private struct PartUse: Sendable {
    var words: [WordUse] = []
    /// The texts Excel names the ranges of queries by.
    var queryTables: Set<Int> = []
    var isLinkPart = false
    var isHistory = false
    var holdsCells = false
}

/// Reads one XML or VML part to its end: formulas where `FormulaPlaces` has them, every other attribute and text as
/// loose words. A part that is not in UTF-8 is read again without the offsets: none of its numbers can be edited.
private final class PartPass: XMLTagHandler, XMLEventHandler {
    private static func main(_ name: String) -> XMLName { XMLName(.spreadsheetML, name) }
    private static let name = XMLName(nil, "name")
    private static let guid = XMLName(nil, "guid")
    private static let relationshipID = XMLName(.officeRelationships, "id")
    private static let vml = XMLName(nil, "xml")
    private static let definedName = main("definedName")
    private static let externalReference = main("externalReference")
    private static let sheet = main("sheet")
    private static let customView = main("customWorkbookView")
    private static let queryTable = main("queryTable")
    private static let externalLink = main("externalLink")
    private static let sharedStrings = main("sst")
    private static let history = ["headers", "revisions"].map(main)
    private static let worksheet = main("worksheet")
    /// Their `name` is the heading of a column and only looks like the name of a range (NAME-001, 2.2).
    private static let columns = ["tableColumn", "queryTableField", "cacheField"].map(main)
    /// Of these only `property/@linkTarget` counts: a property may show a named range (ECMA-376 Part 1, §22.3.2.2).
    private static let customProperties = XMLName(.customProperties, "Properties")
    private static let linkTarget = XMLName(nil, "linkTarget")

    private static let vocabulary: XMLVocabulary = {
        var seen: Set<XMLName> = []
        let silent = UseScanner.silentRoots
        let own = [
            name, guid, relationshipID, vml, definedName, externalReference, sheet, customView, queryTable,
            customProperties, linkTarget, worksheet,
        ]
        return XMLVocabulary(
            (FormulaPlaces.names + own + columns + silent + history).filter { seen.insert($0).inserted })
    }()
    private static let tracked = FormulaPlaces.texts + [externalReference]
    private static let places = FormulaPlaces.Lookup(vocabulary)
    private static func id(_ name: XMLName) -> XMLNameID? { vocabulary.id(of: name) }
    private static let columnIDs = Set(columns.compactMap(id))
    private static let silentIDs = Set(UseScanner.silentRoots.compactMap(id))
    private static let historyIDs = Set(history.compactMap(id))
    private static let cellRootIDs = Set([sharedStrings, worksheet].compactMap(id))
    private static let propertyIDs = Set(UseScanner.propertyRoots.compactMap(id))
    private static let ids = (
        name: id(name), guid: id(guid), relationship: id(relationshipID), vml: id(vml), definedName: id(definedName),
        externalReference: id(externalReference), sheet: id(sheet), customView: id(customView),
        queryTable: id(queryTable), externalLink: id(externalLink), customProperties: id(customProperties),
        linkTarget: id(linkTarget)
    )

    private let isWorkbook: Bool
    private let isData: Bool
    private let knowsBytes: Bool
    /// Formulas, and what is loose outside VML.
    private let words: WordCollector
    /// Loose texts of VML: a number there is a colour (`window [65]`), no link.
    private let withoutNumbers: WordCollector
    /// The title of a sheet, the attributes of a name: no word of them uses a name.
    private let onlyNumbers: WordCollector
    /// The heading of a column: it uses neither a name nor a link.
    private let headings: WordCollector
    private let search: WordSearch

    private var isVML = false
    /// Data of the user under a root that is none of Office: only its formulas and its elements of Office count, and
    /// no number in it is edited, for a number among the data would not be seen.
    private var isForeign = false
    private var isCustomProperties = false
    /// Properties of the document mention nothing and are only read to their end.
    private var isSilent = false
    private var formulaDepth: Int?
    private var nameDepth: Int?
    private var body: String?
    private var use = PartUse()
    private var workbook = WorkbookUse()

    private init(
        _ search: WordSearch, isWorkbook: Bool, isData: Bool, macroSheets: Set<[UInt8]>, knowsBytes: Bool
    ) {
        workbook.bodies = NameBodies(macroSheets: macroSheets)
        self.search = search
        self.isWorkbook = isWorkbook
        self.isData = isData
        self.knowsBytes = knowsBytes
        words = WordCollector(search)
        withoutNumbers = WordCollector(WordSearch(names: search.names, hasLinks: false))
        onlyNumbers = WordCollector(WordSearch(names: nil, hasLinks: search.hasLinks))
        headings = WordCollector(WordSearch(names: nil, hasLinks: search.hasLinks))
    }

    static func read(
        _ part: PartName, of package: any ReadOnlyPackage, limits: ReadLimits, search: WordSearch,
        isWorkbook: Bool = false, isData: Bool = false, macroSheets: Set<[UInt8]> = []
    ) throws -> (use: PartUse, workbook: WorkbookUse, knowsBytes: Bool) {
        let pass = PartPass(
            search, isWorkbook: isWorkbook, isData: isData, macroSheets: macroSheets, knowsBytes: true)
        do throws(SpliceError) {
            _ = try XMLTagWalk.run(
                pass, over: try stream(part, package), vocabulary: vocabulary, tracked: tracked, limits: limits)
            return pass.finish()
        } catch {
            switch error {
            case .read(let error): throw error
            case .cancelled: throw CancellationError()
            case .unsupportedEncoding, .desync, .overlap, .matchCount:
                let pass = PartPass(
                    search, isWorkbook: isWorkbook, isData: isData, macroSheets: macroSheets, knowsBytes: false)
                _ = try readXML(package.stream(part), vocabulary: vocabulary, limits: limits, handler: pass)
                return pass.finish()
            }
        }
    }

    private static func stream(_ part: PartName, _ package: any ReadOnlyPackage) throws(SpliceError) -> PartStream {
        do throws(PartReadError) {
            return try package.stream(part)
        } catch {
            throw .read(error)
        }
    }

    private func finish() -> (use: PartUse, workbook: WorkbookUse, knowsBytes: Bool) {
        use.words = [words, withoutNumbers, onlyNumbers].map { $0.finish() }
        if use.words.contains(where: { !$0.links.counts.isEmpty }) {
            // the numbers of this part change, and the edit does not tell a heading from an unknown place
            use.words.append(WordUse(links: LinkUse(fixed: headings.finish().links.fixed)))
        }
        return (use, workbook, knowsBytes)
    }

    // MARK: events

    var wantsTextRuns: Bool {
        nameDepth == nil && !isCustomProperties && !isSilent && (!isForeign || formulaDepth != nil)
    }

    func start(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) -> XMLDirective {
        let wasOpen = formulaDepth != nil || nameDepth != nil
        let directive = start(element, depth: tag.depth) {
            // `&#91;1]`: libxml2 gives the character, the digits cannot be edited there
            window.withBytes(tag.range) { tag in
                !zip(tag, tag.dropFirst()).contains { $0 == UInt8(ascii: "&") && $1 == UInt8(ascii: "#") }
            } ?? false
        }
        if words.readsLinks, !wasOpen, formulaDepth != nil || nameDepth != nil { window.hold(from: tag.start) }
        return directive
    }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        start(element, depth: element.depth) { false }
    }

    private func start(
        _ element: borrowing XMLStartElement, depth: Int, isPlain: () -> Bool
    ) -> XMLDirective {
        let name = element.name
        if depth == 0 { isForeign = isData && Self.isForeign(element) }
        if isForeign {
            guard !Self.isForeign(element) else { return .proceed }
            return startElsewhere(element, name, depth: depth) { false }
        }
        if depth == 0, let name {
            isVML = name == Self.ids.vml
            isCustomProperties = name == Self.ids.customProperties
            isSilent = Self.propertyIDs.contains(name)
            use.isHistory = Self.historyIDs.contains(name)
            use.holdsCells = Self.cellRootIDs.contains(name)
            if !isSilent, Self.silentIDs.contains(name) {
                use.isLinkPart = name == Self.ids.externalLink
                return .stop
            }
        }
        if isSilent { return .proceed }
        if isCustomProperties {
            if let target = Self.ids.linkTarget.flatMap({ element.attribute($0) }) { words.other(target) }
            return .proceed
        }
        // markup inside the body of a name: its text is still read as one
        guard nameDepth == nil, let name else {
            loose.attributes(of: element, Self.places, isPlain: isPlain)
            return .proceed
        }
        if isWorkbook, let directive = startInWorkbook(element, name, depth: depth) { return directive }
        return startElsewhere(element, name, depth: depth, isPlain: isPlain)
    }

    /// Of a namespace that is none of Office; the root of VML has none at all.
    private static func isForeign(_ element: borrowing XMLStartElement) -> Bool {
        switch element.namespace {
        case .other?: true
        case nil: element.name == nil || element.name != ids.vml
        default: false
        }
    }

    private func startElsewhere(
        _ element: borrowing XMLStartElement, _ name: XMLNameID?, depth: Int, isPlain: () -> Bool
    ) -> XMLDirective {
        guard let name else {
            loose.attributes(of: element, Self.places, isPlain: isPlain)
            return .proceed
        }
        if Self.columnIDs.contains(name) {
            heading(element, name, isPlain)
        } else {
            loose.attributes(of: element, Self.places, isPlain: isPlain)
        }
        if name == Self.ids.queryTable, let title = Self.ids.name.flatMap({ element.attribute($0) }) {
            if let text = search.names?.text(of: Self.rangeName(ofQueryTable: title)) { use.queryTables.insert(text) }
        }
        if formulaDepth == nil, Self.places.isText(name) { formulaDepth = depth }
        return .proceed
    }

    /// As `WordCollector.attributes`, but for the heading.
    private func heading(_ element: borrowing XMLStartElement, _ name: XMLNameID, _ isPlain: () -> Bool) {
        let formulas = Self.places.attributes(of: name)
        element.forEachAttribute { attribute, _, value in
            if let attribute, attribute == Self.ids.name {
                headings.other(value)
            } else if let place = formulas.first(where: { $0.name == attribute }) {
                let isEdited = place.access == .edited && RawFormula.mayHoldNumber(value) && isPlain()
                words.formula(value, isEdited ? .plain : .closed)
            } else {
                loose.other(value)
            }
        }
    }

    private var loose: WordCollector { isVML ? withoutNumbers : words }

    func textRun(_ value: String, depth: Int) -> XMLDirective {
        if formulaDepth == depth {
            words.formula(value, knowsBytes && !isForeign ? .pending : .closed)
        } else {
            loose.other(value)
        }
        return .proceed
    }

    func text(_ value: String, of name: XMLNameID?, depth: Int) -> XMLDirective {
        if nameDepth == depth { body = value }
        return .proceed
    }

    func end(_ name: XMLNameID?, _ element: XMLElementSpan, _ window: XMLTagWindow) -> XMLDirective {
        if formulaDepth == element.depth {
            if words.hasWaiting { words.settle(window.bytes(element.content), at: element.contentStart) }
        } else if nameDepth == element.depth {
            let text = body ?? ""
            let raw = words.readsLinks && RawFormula.mayHoldNumber(text) ? window.bytes(element.content) : nil
            define(text, raw.map { RawFormula($0, at: element.contentStart, in: .content, text: text) })
        } else {
            return .proceed
        }
        if words.readsLinks { window.release() }
        return end(name, depth: element.depth)
    }

    func end(_ name: XMLNameID?, depth: Int) -> XMLDirective {
        if formulaDepth == depth { formulaDepth = nil }
        if nameDepth == depth {
            if !knowsBytes { define(body ?? "", nil) }
            nameDepth = nil
            body = nil
        }
        return .proceed
    }

    // MARK: the workbook

    /// nil: an element like any other.
    private func startInWorkbook(
        _ element: borrowing XMLStartElement, _ name: XMLNameID, depth: Int
    ) -> XMLDirective? {
        switch name {
        case Self.ids.definedName:
            if depth != 2 { workbook.isStrange = true }
            numbers(of: element)
            nameDepth = depth
            return .collectText
        case Self.ids.externalReference:
            if depth != 2 { workbook.isStrange = true }
            workbook.linkCount += 1
            if workbook.linkCount <= Int(LinkUse.limit) {
                workbook.links.append(Self.ids.relationship.flatMap { element.attribute($0) })
            }
            numbers(of: element)
            return .proceed
        case Self.ids.sheet:
            numbers(of: element)
            return .proceed
        case Self.ids.customView:
            if let guid = Self.ids.guid.flatMap({ element.attribute($0) }) {
                // no workbook has as many; what is not kept must not free a name
                if workbook.views.count == 10_000 { workbook.isStrange = true }
                guard !workbook.isStrange else { return nil }
                workbook.views.insert(
                    guid.filter { $0 != "{" && $0 != "}" }.replacing("-", with: "_").lowercased())
            }
            return nil
        default: return nil
        }
    }

    private func numbers(of element: borrowing XMLStartElement) {
        element.forEachAttribute { _, _, value in onlyNumbers.other(value) }
    }

    private func define(_ body: String, _ raw: RawFormula?) {
        var fixed: Set<UInt32> = []
        workbook.bodies.add(body, search.names) { number in
            guard number.meaning != .text else { return }
            if number.meaning == .unknown || raw?.digits(number.range) == nil { fixed.insert(number.number) }
        }
        workbook.fixed.formUnion(fixed)
    }

    /// The range a query fills is named after it, with `_` for whatever a name cannot hold (NAME-001, 2.2).
    private static func rangeName(ofQueryTable title: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in title.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter, .decimalNumber,
                .letterNumber, .otherNumber:
                result.append(scalar)
            default: result.append("_")
            }
        }
        return String(result)
    }
}
