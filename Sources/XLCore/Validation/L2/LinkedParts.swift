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
            + [pivotSource, nameAttribute, queryTable, property, linkTarget, threshold, value, vmlRoot])
    /// The threshold of a colour scale or of a set of icons may be a formula.
    private static let threshold = XMLName(.spreadsheetML, "cfvo")
    private static let value = XMLName(nil, "val")
    private static let vmlRoot = XMLName(nil, "xml")
    private static let vmlRootID = vocabulary.id(of: vmlRoot)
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
    /// Not loaded as a part of the workbook: under a root of its own, attributes there have names of their own.
    private let isUserData: Bool
    private var skipsForeign = false
    private let places = MentionReader.places
    private(set) var found: RemovedNames.Found
    private(set) var leadsElsewhere = false
    var callsRemovedName: Bool { !found.isEmpty }

    init(names: RemovedNames, targets: LinkTargets?, isUserData: Bool = false, limit: Int = 1) {
        self.names = names
        self.targets = targets
        self.isUserData = isUserData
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
        if element.depth == 0, isUserData { skipsForeign = !Self.isOfOffice(element) }
        if skipsForeign, !Self.isOfOffice(element) { return .proceed }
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

    /// VML has a root without a namespace.
    private static func isOfOffice(_ element: borrowing XMLStartElement) -> Bool {
        guard let namespace = element.namespace else { return element.name != nil && element.name == vmlRootID }
        if case .other = namespace { return false }
        return true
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

/// Which parts of the copy a relationship leads to, by its kind.
private struct Incoming: Sendable {
    /// Queries may be there, wherever the part lies.
    private(set) var customXML: Set<String> = []
    private(set) var macros: Set<String> = []
    private(set) var controls: Set<String> = []
    /// By a relationship other than those of pictures and of the user's data.
    private(set) var loaded: Set<String> = []
    /// Every kind a part is called by.
    private var kinds: [String: Set<String>] = [:]

    init(_ graph: PackageGraph) {
        for relationship in graph.relationships {
            guard case .part(let part) = relationship.target else { continue }
            let name = part.asciiLowercased
            kinds[name, default: []].insert(relationship.kind.rawValue)
            switch relationship.kind.rawValue {
            case "customXml": customXML.insert(name)
            case "customXmlProps", "customProperty", "image", "pkg:metadata/thumbnail": break
            case let kind:
                loaded.insert(name)
                if kind == "ms:vbaProject" { macros.insert(name) }
                if kind == "ms:activeXControlBinary" { controls.insert(name) }
            }
        }
    }

    /// Some relationship leads to the part.
    func leads(to name: String) -> Bool { kinds[name] != nil }

    /// What Excel hands to the driver of a printer: every relationship and the type say so. The bytes have to as well.
    func isForPrinter(_ name: String, _ type: String) -> Bool {
        type.hasSuffix("officedocument.spreadsheetml.printersettings") && kinds[name] == ["printerSettings"]
    }
}

/// The first bytes of a part that nothing calls XML.
private struct PartStart {
    private static let length = 4096
    /// Without marks of the order of bytes. nil: they cannot be read, so whoever reads the part has to say so.
    private var bytes: [UInt8]?

    init(_ part: PartName, in package: any ReadOnlyPackage) {
        var buffer = [UInt8](repeating: 0, count: Self.length)
        var filled = 0
        do throws(PartReadError) {
            let source = try package.prefix(part, upTo: Int64(Self.length))
            var isOver = false
            while !isOver, filled < Self.length {
                var outcome: Result<Int, PartReadError> = .success(0)
                buffer.withUnsafeMutableBytes { all in
                    do throws(PartReadError) {
                        outcome = .success(
                            try source.read(into: UnsafeMutableRawBufferPointer(rebasing: all[filled...])))
                    } catch {
                        outcome = .failure(error)
                    }
                }
                let count = try outcome.get()
                filled += count
                isOver = count == 0
            }
            bytes = Array(buffer[..<filled])
        } catch {
            bytes = nil
        }
    }

    /// Not a single byte, as far as it was read.
    var isEmpty: Bool { bytes?.isEmpty == true }

    /// The text begins with "<" and what may follow it. In UTF-16 and UTF-32 all bytes of a character but one are zero.
    var isMarkup: Bool {
        guard let bytes else { return true }
        return [1, 2, 4].contains { size in
            [0, size - 1].contains { place in Self.beginsWithTag(bytes, size: size, place: place) }
        }
    }

    private static func beginsWithTag(_ bytes: [UInt8], size: Int, place: Int) -> Bool {
        var index = 0
        let mark: [UInt8] =
            size == 1 ? [0xEF, 0xBB, 0xBF] : Array(repeating: 0, count: size - 2) + [0xFE, 0xFF]
        if bytes.starts(with: size > 1 && place == 0 ? mark.reversed() : mark) { index = mark.count }
        let first = index
        var isOpen = false
        while index + size <= bytes.count {
            let character = bytes[index..<index + size]
            let isPlain = character.indices.allSatisfy { $0 == index + place || character[$0] == 0 }
            let value = bytes[index + place]
            if isOpen {
                guard isPlain else { return true }
                return value > 0x7F || UnicodeScalar(value).properties.isAlphabetic || "?!_:".utf8.contains(value)
            }
            guard isPlain else { return false }
            if value == UInt8(ascii: "<") {
                isOpen = true
            } else if ![0x20, 0x09, 0x0A, 0x0D].contains(value) {
                return false
            }
            index += size
        }
        // nothing but blanks so far says nothing
        return isOpen || (index > first && bytes.count == length)
    }

    var known: L2KnownBytes { L2KnownBytes(bytes ?? []) }

    /// A `DEVMODE`, or the property list of a Mac, whose DTD no reader here takes. Nothing at all is no loss.
    var isForPrinter: Bool {
        guard let bytes else { return false }
        return bytes.isEmpty || known.isDevmode
            || isMarkup && String(decoding: bytes.filter { $0 != 0 }, as: UTF8.self).contains("<plist")
    }

    /// Other programs begin a drawing in SVG with a DTD; Excel loads no part with one.
    var isDrawingWithDTD: Bool {
        let words = String(decoding: (bytes ?? []).filter { $0 != 0 }, as: UTF8.self).split(
            whereSeparator: \.isWhitespace)
        guard let index = words.firstIndex(where: { $0.hasSuffix("<!DOCTYPE") }), index + 1 < words.count else {
            return false
        }
        return words[index + 1].hasPrefix("svg")
    }
}

private final class L2RootOnly: XMLEventHandler {
    func start(_ element: borrowing XMLStartElement) -> XMLDirective { .stop }
}

/// What the copy says about removed names, part by part: formulas, macros, queries and hyperlinks. For the check of a
/// write and for `xlopt validate`.
struct CopyMentions: Sendable {
    enum Content {
        case formulas, macros, queries, relationships, other
        /// The state of a control, and whatever nobody can tell from its first bytes.
        case controls
    }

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
    /// The parts of the copy by what their relationships say. By OPC key.
    private let links: Incoming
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
        links = Incoming(graph)
        self.limits = limits
        queryBudget = DecompressionBudget(limit: limits.maxTotalUncompressedBytes)
    }

    /// What a part of the copy may hold that calls a name. By the content type, the name of the part, a relationship
    /// or its first bytes: any of them is enough to look, none to pass it over.
    func content(of part: PartName) -> Content {
        if part.relationshipsSource != nil { return .relationships }
        if part.isPackageMetadata { return .other }
        let name = part.asciiLowercased
        let type = contentTypes.contentType(of: part)?.lowercased() ?? ""
        if type == "application/vnd.ms-office.vbaproject" || name.hasSuffix("/vbaproject.bin")
            || links.macros.contains(name)
        {
            return .macros
        }
        let isControl = isControl(name, type)
        if links.isForPrinter(name, type), PartStart(part, in: copy).isForPrinter {
            return isControl ? .controls : .other
        }
        if isMarkup(name, type) {
            // an empty item of data has nothing to say; an empty part of the workbook is damage
            return isUserData(part) && PartStart(part, in: copy).isEmpty ? .other : .formulas
        }
        let start = PartStart(part, in: copy)
        guard start.isMarkup else {
            if isControl { return .controls }
            if links.customXML.contains(name) { return .queries }
            return start.isEmpty || !Self.isSearched(start) ? .other : .controls
        }
        if start.isDrawingWithDTD, !links.loaded.contains(name) {
            return isControl ? .controls : links.customXML.contains(name) ? .queries : .other
        }
        // also if it is called a control: the name of a part is no reason to miss the formulas of a chart
        return .formulas
    }

    /// Of a part that is no text.
    private static func isSearched(_ start: PartStart) -> Bool {
        switch start.known.kind {
        case .picture, .packed: false
        case .compound, .unknown: true
        }
    }

    /// The saved state of a control, by any sign; `activeX1.bin` is enough.
    private func isControl(_ name: String, _ type: String) -> Bool {
        if type == "application/vnd.ms-office.activex" || links.controls.contains(name) { return true }
        guard name.hasSuffix(".bin"), let start = name.range(of: "activex", options: .backwards) else { return false }
        return name[start.upperBound...].dropLast(4).allSatisfy { $0.isASCII && $0.isNumber }
    }

    private func isMarkup(_ name: String, _ type: String) -> Bool {
        type.hasSuffix("xml") && !type.hasPrefix("image/") || type.hasSuffix("vmldrawing")
            || name.hasSuffix(".xml") || name.hasSuffix(".vml")
    }

    private static func isCustom(_ name: String) -> Bool { name.hasPrefix("/customxml/") }

    /// Of a part with markup: Excel does not load it as a part of the workbook, so words there are the user's own.
    private func isUserData(_ part: PartName) -> Bool {
        let name = part.asciiLowercased
        guard !links.loaded.contains(name) else { return false }
        return Self.isCustom(name) || !isMarkup(name, contentTypes.contentType(of: part)?.lowercased() ?? "")
    }

    private func mayHoldQueries(_ part: PartName) -> Bool {
        links.customXML.contains(part.asciiLowercased) || Self.isCustom(part.asciiLowercased)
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
            // of a part nothing leads to nobody knows whose words it has
            let isUserData = isUserData(part) && links.leads(to: part.asciiLowercased)
            let root = names.isEmpty ? nil : try root(of: part)
            // the journal of a shared workbook holds old names and formulas
            if root?.namespace == .spreadsheetML, ["headers", "revisions"].contains(root?.localName) {
                throw .unreadable(row: nil)
            }
            let reader = MentionReader(names: names, targets: targets, isUserData: isUserData, limit: limit)
            try reader.read(open(part, in: copy), limits: limits)
            var known = reader.found
            let type = contentTypes.contentType(of: part)?.lowercased() ?? ""
            if !names.isEmpty, isControl(part.asciiLowercased, type) { known = try controls(part, names, known) }
            // the relationship to the queries may be lost: their root tells
            guard mayHoldQueries(part) || root?.localName == "DataMashup", !names.isEmpty else {
                return .read(known, leadsElsewhere: reader.leadsElsewhere)
            }
            let inQueries = try queries(part, names, known)
            guard case .read(let found, _) = inQueries else {
                return known.isEmpty ? inQueries : .read(known, leadsElsewhere: reader.leadsElsewhere)
            }
            return .read(found, leadsElsewhere: reader.leadsElsewhere)
        case .relationships:
            let reader = HyperlinkReader(names: names, limit: limit)
            try reader.read(open(part, in: copy), limits: limits)
            return .read(reader.found, leadsElsewhere: false)
        case .macros: return try macros(part, names, positions, limit)
        case .queries:
            var known = RemovedNames.Found(limit: limit)
            let start = PartStart(part, in: copy)
            if !start.isMarkup, Self.isSearched(start) { known = try controls(part, names, known) }
            let inQueries = try queries(part, names, known)
            if case .unreadable = inQueries, !known.isEmpty { return .read(known, leadsElsewhere: false) }
            return inQueries
        case .controls:
            let isCompound = PartStart(part, in: copy).known.kind == .compound
            let isControl = isControl(part.asciiLowercased, contentTypes.contentType(of: part)?.lowercased() ?? "")
            // macros under the name of something else
            if isCompound, !isControl, case .project = VBAReader.read(part, in: copy, limits: limits) {
                return try macros(part, names, positions, limit)
            }
            let known = RemovedNames.Found(limit: limit)
            return .read(
                try controls(part, names, known, mayBeDocument: isCompound && !isControl), leadsElsewhere: false)
        case .other: return .read(RemovedNames.Found(), leadsElsewhere: false)
        }
    }

    private func root(of part: PartName) throws(SheetFormError) -> XMLName? {
        let source = try open(part, in: copy)
        do throws(PartReadError) {
            return try XMLReader(vocabulary: XMLVocabulary([]), limits: limits).parse(source, handler: L2RootOnly())
                .rootName
        } catch {
            throw Task.isCancelled ? .cancelled : .unreadable(row: nil)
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
    private static let maxControlBytes = 32 << 20
    private static let binaryPiece = 1 << 20
    /// The end of a piece is read again with the next one: longer than any name in UTF-16.
    private static let binaryOverlap = 4 << 10

    /// - Parameter mayBeDocument: a compound file past the limit is a document of another program, not a control.
    private func controls(
        _ part: PartName, _ names: RemovedNames, _ known: RemovedNames.Found, mayBeDocument: Bool = false
    ) throws(SheetFormError) -> RemovedNames.Found {
        var found = known
        let source = try open(part, in: copy)
        var buffer = [UInt8](repeating: 0, count: Self.binaryPiece)
        var (filled, total) = (0, 0)
        while !found.isFull {
            if Task.isCancelled { throw .cancelled }
            var outcome: Result<Int, PartReadError> = .success(0)
            buffer.withUnsafeMutableBytes { all in
                do throws(PartReadError) {
                    outcome = .success(try source.read(into: UnsafeMutableRawBufferPointer(rebasing: all[filled...])))
                } catch {
                    outcome = .failure(error)
                }
            }
            guard case .success(let count) = outcome else { throw .unreadable(row: nil) }
            filled += count
            total += count
            if total > Self.maxControlBytes {
                if mayBeDocument { break }
                throw .unreadable(row: nil)
            }
            guard count == 0 || filled == buffer.count else { continue }
            names.find(inBinary: Array(buffer[..<filled]), &found)
            if count == 0 { break }
            buffer.replaceSubrange(0..<Self.binaryOverlap, with: Array(buffer[(filled - Self.binaryOverlap)...]))
            filled = Self.binaryOverlap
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

    // MARK: a new name of a sheet

    /// How the old name of a sheet is looked for in a part.
    enum SheetSearch {
        /// By its elements: a formula, an attribute and a word of the user say different things there.
        case markup
        case relationships
        /// Was it said? A macro, a query, or `nil` for the bytes of a control and of whatever nobody can tell.
        case searched(Bool, ContentMention.Kind?)
        case nothing
    }

    /// `names`: as `L2Fold` has them, with a doubled apostrophe too. They have blanks and commas, so unlike the name of
    /// a range they are no words, and are looked for as pieces of text.
    func search(_ part: PartName, for names: [String]) throws(SheetFormError) -> SheetSearch {
        func isIn(_ texts: [String]) throws(SheetFormError) -> Bool {
            var search = SubstringSearch(names)
            for text in texts where !search.look(in: Array(L2Fold.of(text).utf8)) { throw .cancelled }
            return search.found.contains(true)
        }
        func isInBytes() throws(SheetFormError) -> Bool { try find(names, inBytesOf: part) }
        switch content(of: part) {
        case .other: return .nothing
        case .relationships: return .relationships
        case .formulas where !mayHoldQueries(part): return .markup
        case .formulas, .queries:
            switch MashupReader.read(part, in: copy, limits: limits, budget: queryBudget) {
            case .absent: return PartStart(part, in: copy).isMarkup ? .markup : .searched(try isInBytes(), nil)
            case .queries(let queries): return .searched(try isIn([queries.text]), .query)
            case .unreadable: return .searched(try isInBytes(), .query)
            }
        case .macros, .controls:
            guard case .project(let project) = VBAReader.read(part, in: copy, limits: limits) else {
                let isMacros = if case .macros = content(of: part) { true } else { false }
                return .searched(try isInBytes(), isMacros ? .macro : nil)
            }
            if try isIn(project.modules) { return .searched(true, .macro) }
            guard let inForms = project.mentionedInForms(names, fold: L2Fold.ofBinary) else { throw .cancelled }
            return .searched(inForms.contains(true), .macro)
        }
    }

    /// In single bytes, in UTF-8 or in UTF-16 from either offset.
    private func find(_ names: [String], inBytesOf part: PartName) throws(SheetFormError) -> Bool {
        let source = try open(part, in: copy)
        var search = SubstringSearch(names)
        var buffer = [UInt8](repeating: 0, count: Self.binaryPiece)
        var (filled, total) = (0, 0)
        while true {
            if Task.isCancelled { throw .cancelled }
            var outcome: Result<Int, PartReadError> = .success(0)
            buffer.withUnsafeMutableBytes { all in
                do throws(PartReadError) {
                    outcome = .success(try source.read(into: UnsafeMutableRawBufferPointer(rebasing: all[filled...])))
                } catch {
                    outcome = .failure(error)
                }
            }
            guard case .success(let count) = outcome else { throw .unreadable(row: nil) }
            filled += count
            total += count
            if total > Self.maxControlBytes { throw .unreadable(row: nil) }
            guard count == 0 || filled == buffer.count else { continue }
            let bytes = buffer[..<filled]
            var readings = [
                String(String.UnicodeScalarView(bytes.map { Unicode.Scalar($0) })),
                String(decoding: bytes, as: UTF8.self),
            ]
            for start in 0...1 {
                let units = stride(from: start, to: bytes.count - 1, by: 2).map {
                    UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8
                }
                readings.append(String(decoding: units, as: UTF16.self))
            }
            for reading in readings where !search.look(in: Array(L2Fold.ofBinary(reading).utf8)) { throw .cancelled }
            if search.found.contains(true) { return true }
            if count == 0 { return false }
            buffer.replaceSubrange(0..<Self.binaryOverlap, with: Array(buffer[(filled - Self.binaryOverlap)...]))
            filled = Self.binaryOverlap
        }
    }

    func open(_ part: PartName, in package: any ReadOnlyPackage) throws(SheetFormError) -> any ByteSource {
        do throws(PartReadError) {
            return try package.stream(part)
        } catch {
            throw .unreadable(row: nil)
        }
    }
}
