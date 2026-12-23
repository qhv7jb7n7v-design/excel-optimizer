import Foundation
import XLPackage

// Parts of the copy other than sheets, for L2 (design 4.2, 7.2, items 3 and 4): the ones the plan edits are the
// source's bytes once the numbers of links are read back, and no part mentions a removed name or keeps a number that
// now leads to another workbook.

/// A stream of bytes as SHA-256.
enum L2Bytes {
    static func digest(_ source: any ByteSource) throws(SheetFormError) -> [UInt8] {
        var digest = L2Digest()
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        while true {
            if Task.isCancelled { throw .cancelled }
            var outcome: Result<Int, PartReadError> = .success(0)
            buffer.withUnsafeMutableBytes { bytes in
                do throws(PartReadError) {
                    outcome = .success(try source.read(into: bytes))
                } catch {
                    outcome = .failure(error)
                }
            }
            guard case .success(let count) = outcome else { throw .unreadable(row: nil) }
            if count == 0 { return digest.finish() ?? [] }
            buffer.withUnsafeBufferPointer { digest.append(UnsafeBufferPointer(rebasing: $0[..<count])) }
        }
    }
}

enum LinkedPart {
    /// The digest of the copy of a part, with the numbers of the source.
    static func digest(
        _ copy: any ByteSource, targets: LinkTargets, limits: ReadLimits
    ) throws(SheetFormError) -> [UInt8] {
        let handler = L2PartHandler(targets: targets, tap: L2SourceTap(copy), readsLists: false)
        try handler.run(limits: limits)
        return handler.form.outside
    }

    /// The source without the elements of the plan (`pageSetup/@r:id`), as nothing but its numbers may differ.
    static func digest(
        source: L2SheetSource, without elements: [XMLEdit], limits: ReadLimits
    ) throws(SheetFormError) -> [UInt8] {
        do {
            guard !elements.isEmpty else { return try L2Bytes.digest(try source.open()) }
            let ranges = try XMLSplice.locate(elements.map(\.spliceEdit), in: try source.open(), limits: limits)
            return try L2Bytes.digest(SplicedSource(try source.open(), ranges: ranges))
        } catch {
            if Task.isCancelled { throw .cancelled }
            throw .unreadable(row: nil)
        }
    }
}

/// Reads a part with formulas once and hashes its bytes, those of a formula with the numbers of the source. The two
/// lists of the workbook go into digests of their own. Memory: a tag, a text and a chunk, and 24 bytes a name.
final class L2PartHandler: XMLTagHandler {
    private static func main(_ name: String) -> XMLName { XMLName(.spreadsheetML, name) }
    private static let lists = ["definedNames", "externalReferences"].map(main)
    private static let items = ["definedName", "externalReference"].map(main)
    private static let name = XMLName(nil, "name")
    private static let vocabulary: XMLVocabulary = {
        var names = L2Places.texts + L2Places.attributes
        for name in lists + items + [name] where !names.contains(name) { names.append(name) }
        return XMLVocabulary(names)
    }()
    private static let tracked = L2Places.texts + (lists + items).filter { !L2Places.texts.contains($0) }

    private let targets: LinkTargets?
    private let tap: L2SourceTap
    private let readsLists: Bool
    private let places = L2Places.Lookup(vocabulary)
    private let listIDs = lists.map(vocabulary.id(of:))
    private let itemIDs = items.map(vocabulary.id(of:))
    private let nameID = vocabulary.id(of: name)

    private(set) var form = BookForm()
    private var outside = L2Digest()
    private var frame = L2Digest()
    private var item = L2Digest()
    private var itemName: UInt64 = 0
    private var list: Int?
    private var isInItem = false
    private var textDepth: Int?
    /// Bytes before this offset are in a digest.
    private var taken: Int64 = 0
    private var isFinished = false
    private var attributes: [L2Attribute] = []

    init(targets: LinkTargets?, tap: L2SourceTap, readsLists: Bool) {
        self.targets = targets.flatMap { $0.isIdentity ? nil : $0 }
        self.tap = tap
        self.readsLists = readsLists
    }

    func run(limits: ReadLimits) throws(SheetFormError) {
        do throws(SpliceError) {
            let summary = try XMLTagWalk.run(
                self, over: tap, vocabulary: Self.vocabulary, tracked: Self.tracked, limits: limits)
            guard !summary.stoppedEarly else { throw .desync }
        } catch {
            if error == .cancelled || Task.isCancelled { throw .cancelled }
            throw .unreadable(row: nil)
        }
        guard isFinished, let rest = tap.rest(from: taken) else { throw .unreadable(row: nil) }
        outside.append(Array(rest))
        form.outside = outside.finish() ?? []
    }

    func start(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) -> XMLDirective {
        if element.depth == 0 {
            guard tag.start <= Int64(tap.head.count) else { return .stop }
            outside.append(Array(tap.head[..<Int(tag.start)]))
            taken = tag.start
        }
        take(to: tag.start, window)
        if readsLists, let name = element.name {
            if let index = listIDs.firstIndex(of: name) {
                // one list of each kind, a child of the root
                guard element.depth == 1, !form.lists.contains(index) else { return .stop }
                form.lists.insert(index)
                list = index
            } else if let index = itemIDs.firstIndex(of: name) {
                guard list == index, element.depth == 2 else { return .stop }
                isInItem = true
                itemName = nameID.flatMap { element.attribute($0) }.map(RemovedNames.hash(of:)) ?? 0
            }
        }
        if let targets, places.hasFormula(element) {
            let changed = window.withBytes(tag.range) { L2Places.translated(tag: $0, targets, &attributes) } ?? nil
            if let changed {
                append(changed)
                taken = tag.end
            }
        }
        take(to: tag.end, window)
        guard targets != nil, places.isText(element.name) else { return .proceed }
        textDepth = element.depth
        return .skipChildren
    }

    func end(_ name: XMLNameID?, _ element: XMLElementSpan, _ window: XMLTagWindow) -> XMLDirective {
        if textDepth == element.depth {
            textDepth = nil
            if let targets, let changed = window.withBytes(element.content, targets.translated) ?? nil {
                append(changed)
                taken = element.contentEnd
            }
        }
        take(to: element.end, window)
        if list != nil {
            if element.depth == 2, isInItem {
                isInItem = false
                let digest = L2ItemDigest(item.finish() ?? [])
                if list == 0 {
                    form.names.append(BookForm.Name(digest: digest, text: itemName))
                } else {
                    form.references.append(digest)
                }
            } else if element.depth == 1 {
                form.frames[list == 0 ? 0 : 1] = frame.finish() ?? []
                list = nil
            }
        }
        if element.depth == 0 { isFinished = true }
        return .proceed
    }

    private func take(to offset: Int64, _ window: XMLTagWindow) {
        if offset > taken {
            window.withBytes(taken..<offset) { bytes in
                if isInItem {
                    item.append(bytes)
                } else if list != nil {
                    frame.append(bytes)
                } else {
                    outside.append(bytes)
                }
            }
            taken = offset
        }
        window.hold(from: taken)
    }

    private func append(_ bytes: [UInt8]) {
        bytes.withUnsafeBufferPointer { bytes in
            if isInItem {
                item.append(bytes)
            } else if list != nil {
                frame.append(bytes)
            } else {
                outside.append(bytes)
            }
        }
    }
}

/// Half of a SHA-256: 16 bytes for each of 122 thousand names.
struct L2ItemDigest: Sendable, Hashable {
    private let high, low: UInt64

    init(_ digest: [UInt8]) {
        high = digest.prefix(8).reduce(0) { $0 << 8 | UInt64($1) }
        low = digest.dropFirst(8).prefix(8).reduce(0) { $0 << 8 | UInt64($1) }
    }
}

/// Looks through a part of the copy for what must not be there. Only formulas are read: a cell or a note that says
/// the name of a removed name is no use of it.
final class MentionReader: XMLEventHandler {
    /// Roots under which the schemas know no formula; the word may stand there as a text.
    private static let silentRoots: [XMLName] =
        ["sst", "styleSheet", "comments", "calcChain", "pivotCacheRecords", "externalLink"].map {
            XMLName(.spreadsheetML, $0)
        } + [XMLName(.drawingML, "theme"), XMLName(.threadedComments, "ThreadedComments")]
    private static let grid = ["row", "c", "v", "is"].map { XMLName(.spreadsheetML, $0) }
    /// The source of a pivot table: a name or a table.
    private static let pivotSource = XMLName(.spreadsheetML, "worksheetSource")
    private static let nameAttribute = XMLName(nil, "name")
    /// Excel names the range a query fills after the query.
    private static let queryTable = XMLName(.spreadsheetML, "queryTable")
    /// A property of the document linked to the content of a name (ECMA-376 Part 1, 22.3.2.2).
    private static let property = XMLName(.customProperties, "property")
    private static let linkTarget = XMLName(nil, "linkTarget")
    private static let vocabulary = XMLVocabulary(
        L2Places.texts + L2Places.attributes + silentRoots + grid
            + [pivotSource, nameAttribute, queryTable, property, linkTarget, threshold, value])
    /// The threshold of a colour scale or of a set of icons may be a formula.
    private static let threshold = XMLName(.spreadsheetML, "cfvo")
    private static let value = XMLName(nil, "val")
    private static let propertyID = vocabulary.id(of: property)
    private static let thresholdID = vocabulary.id(of: threshold)
    private static let valueID = vocabulary.id(of: value)
    private static let nameBodyID = vocabulary.id(of: XMLName(.spreadsheetML, "definedName"))
    /// Where the functions of macros may stand: cells and names.
    private static let macroIDs = Set(
        [XMLName(.spreadsheetML, "f"), XMLName(.excel2006, "f")].compactMap(vocabulary.id(of:)))
    private static let linkTargetID = vocabulary.id(of: linkTarget)
    private static let pivotSourceID = vocabulary.id(of: pivotSource)
    private static let nameID = vocabulary.id(of: nameAttribute)
    private static let queryTableID = vocabulary.id(of: queryTable)
    private static let places = L2Places.Lookup(vocabulary)
    private static let silentIDs = Set(silentRoots.compactMap(vocabulary.id(of:)))
    private static let gridIDs = Set(grid.compactMap(vocabulary.id(of:)))

    private let names: RemovedNames
    /// nil: the numbers of this part are compared elsewhere.
    private let targets: LinkTargets?
    private let places = MentionReader.places
    private(set) var found: RemovedNames.Found
    private(set) var leadsElsewhere = false
    var callsRemovedName: Bool { !found.isEmpty }

    init(names: RemovedNames, targets: LinkTargets?, limit: Int = 1) {
        self.names = names
        self.targets = targets
        found = RemovedNames.Found(limit: limit)
    }

    func read(_ source: any ByteSource, limits: ReadLimits) throws(SheetFormError) {
        do throws(PartReadError) {
            let summary = try XMLReader(vocabulary: Self.vocabulary, limits: limits).parse(source, handler: self)
            if summary.cancelled { throw .missing }
        } catch {
            if Task.isCancelled { throw .cancelled }
            throw .unreadable(row: nil)
        }
    }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        if let name = element.name {
            if element.depth == 0, Self.silentIDs.contains(name) { return .stop }
            if places.isText(name) { return .collectText }
            if Self.gridIDs.contains(name) { return .proceed }
            if name == Self.pivotSourceID, let source = Self.nameID.flatMap({ element.attribute($0) }) {
                look(at: source)
            }
            if name == Self.queryTableID, let title = Self.nameID.flatMap({ element.attribute($0) }) {
                names.find(named: Self.rangeName(title), &found)
            }
            if name == Self.thresholdID, let value = Self.valueID.flatMap({ element.attribute($0) }) {
                look(at: value)
            }
            if name == Self.propertyID {
                if let target = Self.linkTargetID.flatMap({ element.attribute($0) }) { look(at: target) }
                return directive
            }
        }
        if element.attributeCount > 0 {
            for name in places.attributes {
                if let value = element.attribute(name) { look(at: value) }
            }
        }
        return directive
    }

    func text(_ value: String, of name: XMLNameID?, depth: Int) -> XMLDirective {
        look(at: value, isNameBody: name == Self.nameBodyID, readsMacros: name.map(Self.macroIDs.contains) ?? false)
        return directive
    }

    /// Whatever is no letter and no digit is `_` in the name.
    private static func rangeName(_ title: String) -> String {
        String(
            String.UnicodeScalarView(
                title.unicodeScalars.map { scalar in
                    let isMark = [.nonspacingMark, .spacingMark, .enclosingMark].contains(
                        scalar.properties.generalCategory)
                    return CharacterSet.alphanumerics.contains(scalar) && !isMark ? scalar : "_"
                }))
    }

    private var directive: XMLDirective {
        (found.isFull || names.isEmpty) && (leadsElsewhere || targets == nil) ? .stop : .proceed
    }

    private func look(at formula: String, isNameBody: Bool = false, readsMacros: Bool = false) {
        var formula = formula
        formula.withUTF8 { bytes in
            if !found.isFull, !names.isEmpty {
                if isNameBody {
                    // whether that name is in use is not known here: `NameCallers`
                    let calls = found.calls
                    names.withoutCallers.find(calledIn: bytes, &found)
                    found.calls = calls
                } else {
                    names.find(calledIn: bytes, &found, readsMacros: readsMacros)
                }
            }
            if !leadsElsewhere, let targets, !targets.keepsAll(in: bytes) { leadsElsewhere = true }
        }
    }
}

/// Looks through the texts of cells of a sheet, or through the shared strings, for names a `HYPERLINK` with a computed
/// address may lead to.
final class CellMentionReader: XMLEventHandler {
    private static let roots = ["worksheet", "sst"].map { XMLName(.spreadsheetML, $0) }
    private static let names = ["c", "v", "t", "si", "is", "rPh"].map { XMLName(.spreadsheetML, $0) }
    private static let type = XMLName(nil, "t")
    private static let vocabulary = XMLVocabulary(roots + names + [type])
    private static let rootIDs = Set(roots.compactMap(vocabulary.id(of:)))
    private static let ids = names.map(vocabulary.id(of:))
    private static let typeID = vocabulary.id(of: type)

    private let names: RemovedNames
    private(set) var found: RemovedNames.Found
    private var isFormulaText = false
    private var phonetics = 0
    /// The runs of one string.
    private var runs: String?

    init(names: RemovedNames, limit: Int = 1) {
        self.names = names
        found = RemovedNames.Found(limit: limit)
    }

    func read(_ source: any ByteSource, limits: ReadLimits) throws(SheetFormError) {
        do throws(PartReadError) {
            let summary = try XMLReader(vocabulary: Self.vocabulary, limits: limits).parse(source, handler: self)
            if summary.cancelled { throw .missing }
        } catch {
            if Task.isCancelled { throw .cancelled }
            throw .unreadable(row: nil)
        }
    }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        if element.depth == 0, !(element.name.map(Self.rootIDs.contains) ?? false) { return .stop }
        guard let name = element.name else { return .proceed }
        if name == Self.ids[0] {
            isFormulaText = Self.typeID.flatMap { element.attribute($0) } == "str"
        } else if name == Self.ids[1] {
            return isFormulaText ? .collectText : .proceed
        } else if name == Self.ids[2] {
            return runs != nil && phonetics == 0 ? .collectText : .proceed
        } else if name == Self.ids[3] || name == Self.ids[4] {
            runs = ""
        } else if name == Self.ids[5] {
            phonetics += 1
        }
        return .proceed
    }

    func text(_ value: String, of name: XMLNameID?, depth: Int) -> XMLDirective {
        if name == Self.ids[1] { names.find(inCell: value, &found) } else { runs?.append(value) }
        return found.isFull ? .stop : .proceed
    }

    func end(_ name: XMLNameID?, depth: Int) -> XMLDirective {
        guard let name else { return .proceed }
        if name == Self.ids[5] { phonetics -= 1 }
        if name == Self.ids[3] || name == Self.ids[4], let text = runs {
            runs = nil
            names.find(inCell: text, &found)
        }
        return found.isFull ? .stop : .proceed
    }
}

/// Looks through a `.rels` for hyperlinks to a place in this workbook: `#Name`, `#Sheet!Name`. An address of another
/// file says nothing about the names of this one.
final class HyperlinkReader: XMLEventHandler {
    private static let type = XMLName(nil, "Type")
    private static let target = XMLName(nil, "Target")
    private static let vocabulary = XMLVocabulary([type, target])
    private static let typeID = vocabulary.id(of: type)
    private static let targetID = vocabulary.id(of: target)

    private let names: RemovedNames
    private(set) var found: RemovedNames.Found

    init(names: RemovedNames, limit: Int = 1) {
        self.names = names
        found = RemovedNames.Found(limit: limit)
    }

    func read(_ source: any ByteSource, limits: ReadLimits) throws(SheetFormError) {
        do throws(PartReadError) {
            let summary = try XMLReader(vocabulary: Self.vocabulary, limits: limits).parse(source, handler: self)
            if summary.cancelled { throw .missing }
        } catch {
            if Task.isCancelled { throw .cancelled }
            throw .unreadable(row: nil)
        }
    }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        guard let targetID = Self.targetID, let typeID = Self.typeID, let target = element.attribute(targetID),
            target.utf8.first == UInt8(ascii: "#"),
            element.attribute(typeID)?.lowercased().hasSuffix("/hyperlink") == true
        else { return .proceed }
        let place = Array(target.utf8.dropFirst())
        for text in [place, Self.decoded(place)] {
            text.withUnsafeBufferPointer { names.find(calledIn: $0, &found) }
        }
        return found.isFull ? .stop : .proceed
    }

    /// `%41` is `A`; a `%` without two digits stays.
    static func decoded(_ text: [UInt8]) -> [UInt8] {
        guard text.contains(UInt8(ascii: "%")) else { return text }
        var result: [UInt8] = []
        var index = 0
        while index < text.count {
            if text[index] == UInt8(ascii: "%"), index + 2 < text.count, let high = digit(text[index + 1]),
                let low = digit(text[index + 2])
            {
                result.append(high << 4 | low)
                index += 3
            } else {
                result.append(text[index])
                index += 1
            }
        }
        return result
    }

    private static func digit(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0")
        case UInt8(ascii: "A")...UInt8(ascii: "F"): byte - UInt8(ascii: "A") + 10
        case UInt8(ascii: "a")...UInt8(ascii: "f"): byte - UInt8(ascii: "a") + 10
        default: nil
        }
    }
}

/// What the copy says about removed names, part by part: formulas, macros, queries and hyperlinks. For the check of a
/// write and for `xlopt validate`.
struct CopyMentions: Sendable {
    enum Content { case formulas, macros, queries, controls, relationships, other }

    enum Reading {
        case read(RemovedNames.Found, leadsElsewhere: Bool)
        /// A project of macros or queries nobody can read in the copy.
        case unreadable(sourceReads: Bool)
    }

    let source: any ReadOnlyPackage
    let copy: any ReadOnlyPackage
    let workbook: PartName
    let contentTypes: ContentTypes
    let limits: ReadLimits
    /// By OPC key: parts with a relationship of custom XML, wherever they lie. Queries may be there.
    private let customXML: Set<String>
    /// Of the packages inside the queries of both books.
    private let queryBudget: DecompressionBudget

    init(
        source: any ReadOnlyPackage, copy: any ReadOnlyPackage, workbook: PartName, graph: PackageGraph,
        limits: ReadLimits
    ) {
        self.source = source
        self.copy = copy
        self.workbook = workbook
        contentTypes = graph.contentTypes
        customXML = Set(
            graph.relationships.compactMap { relationship in
                guard relationship.kind.rawValue == "customXml", case .part(let part) = relationship.target else {
                    return nil
                }
                return part.asciiLowercased
            })
        self.limits = limits
        queryBudget = DecompressionBudget(limit: limits.maxTotalUncompressedBytes)
    }

    /// What a part of the copy may hold that calls a name. By the content type or by the name of the part: either
    /// is enough to look.
    func content(of part: PartName) -> Content {
        if part.relationshipsSource != nil { return .relationships }
        if part.isPackageMetadata { return .other }
        let content = ownContent(of: part)
        return content == .other && customXML.contains(part.asciiLowercased) ? .queries : content
    }

    private func ownContent(of part: PartName) -> Content {
        let name = part.asciiLowercased
        let type = contentTypes.contentType(of: part)?.lowercased() ?? ""
        // no formula of the workbook stands there, but queries may, whatever the part is called
        if name.hasPrefix("/customxml/") {
            let file = name.split(separator: "/").last ?? ""
            return (name.hasSuffix(".xml") || type.hasSuffix("xml")) && !file.hasPrefix("itemprops") ? .queries : .other
        }
        // of the properties only those of the user may be linked to a name
        if name.hasPrefix("/docprops/") {
            return name == "/docprops/custom.xml" || type.hasSuffix("custom-properties+xml") ? .formulas : .other
        }
        if type == "application/vnd.ms-office.vbaproject" || name.hasSuffix("/vbaproject.bin") { return .macros }
        // the saved state of a control: `activeX1.bin`
        if name.hasSuffix(".bin"), let start = name.range(of: "activex", options: .backwards),
            name[start.upperBound...].dropLast(4).allSatisfy({ $0.isASCII && $0.isNumber })
        {
            return .controls
        }
        let isMarkup =
            type.hasSuffix("xml") && !type.hasPrefix("image/") || type.hasSuffix("vmldrawing")
            || name.hasSuffix(".xml") || name.hasSuffix(".vml")
        return isMarkup ? .formulas : .other
    }

    /// - Parameters:
    ///   - targets: nil: the numbers of this part are compared elsewhere.
    ///   - positions: of the removed names in the source: the forms of a macro project are searched for their texts.
    ///   - limit: reading stops at this many names.
    func read(
        _ part: PartName, names: RemovedNames, targets: LinkTargets?, positions: Set<Int>, limit: Int
    ) throws(SheetFormError) -> Reading {
        switch content(of: part) {
        case .formulas:
            let reader = MentionReader(names: names, targets: targets, limit: limit)
            try reader.read(open(part, in: copy), limits: limits)
            guard customXML.contains(part.asciiLowercased), !names.isEmpty else {
                return .read(reader.found, leadsElsewhere: reader.leadsElsewhere)
            }
            let inQueries = try queries(part, names, reader.found)
            guard case .read(let found, _) = inQueries else {
                return reader.found.isEmpty ? inQueries : .read(reader.found, leadsElsewhere: reader.leadsElsewhere)
            }
            return .read(found, leadsElsewhere: reader.leadsElsewhere)
        case .relationships:
            let reader = HyperlinkReader(names: names, limit: limit)
            try reader.read(open(part, in: copy), limits: limits)
            return .read(reader.found, leadsElsewhere: false)
        case .macros: return try macros(part, names, positions, limit)
        case .queries: return try queries(part, names, RemovedNames.Found(limit: limit))
        case .controls: return .read(try controls(part, names, limit), leadsElsewhere: false)
        case .other: return .read(RemovedNames.Found(), leadsElsewhere: false)
        }
    }

    /// The names the texts of cells in this part may lead a link to; none if it is no sheet and no shared strings.
    func readCells(
        _ part: PartName, names: RemovedNames, limit: Int
    ) throws(SheetFormError) -> RemovedNames.Found {
        let reader = CellMentionReader(names: names, limit: limit)
        try reader.read(open(part, in: copy), limits: limits)
        return reader.found
    }

    /// A control holds its settings and maybe a picture; a larger one is not read.
    private static let maxControlBytes: Int64 = 32 << 20

    private func controls(
        _ part: PartName, _ names: RemovedNames, _ limit: Int
    ) throws(SheetFormError) -> RemovedNames.Found {
        var found = RemovedNames.Found(limit: limit)
        do throws(PartReadError) {
            names.find(inBinary: try copy.stream(part).readAll(maxBytes: Self.maxControlBytes), &found)
        } catch {
            if Task.isCancelled { throw .cancelled }
            throw .unreadable(row: nil)
        }
        return found
    }

    private func macros(
        _ part: PartName, _ names: RemovedNames, _ positions: Set<Int>, _ limit: Int
    ) throws(SheetFormError) -> Reading {
        guard case .project(let project) = VBAReader.read(part, in: copy, limits: limits) else {
            if case .project = VBAReader.read(part, in: source, limits: limits) {
                return .unreadable(sourceReads: true)
            }
            if Task.isCancelled { throw .cancelled }
            return .unreadable(sourceReads: false)
        }
        var found = RemovedNames.Found(limit: limit)
        for module in project.modules where !found.isFull { names.find(mentionedIn: module, &found) }
        guard !found.isFull, project.hasForms else { return .read(found, leadsElsewhere: false) }
        let texts = try BookNameTexts.read(positions, open(workbook, in: source), limits: limits)
        guard let inForms = project.mentionedInForms(texts, fold: L2Fold.ofBinary) else { throw .cancelled }
        for (text, isThere) in zip(texts, inForms) where isThere { found.add(RemovedNames.hash(of: text)) }
        return .read(found, leadsElsewhere: false)
    }

    private func queries(
        _ part: PartName, _ names: RemovedNames, _ known: RemovedNames.Found
    ) throws(SheetFormError) -> Reading {
        func read(_ package: any ReadOnlyPackage) -> MashupReading {
            MashupReader.read(part, in: package, limits: limits, budget: queryBudget)
        }
        var found = known
        switch read(copy) {
        case .absent: break
        case .queries(let queries):
            names.find(mentionedIn: queries.text, &found)
            if queries.readsWholeNameList { found.calls.insert(.list) }
        case .unreadable:
            if case .queries = read(source) { return .unreadable(sourceReads: true) }
            if Task.isCancelled { throw .cancelled }
            return .unreadable(sourceReads: false)
        }
        return .read(found, leadsElsewhere: false)
    }

    func open(_ part: PartName, in package: any ReadOnlyPackage) throws(SheetFormError) -> any ByteSource {
        do throws(PartReadError) {
            return try package.stream(part)
        } catch {
            throw .unreadable(row: nil)
        }
    }
}
