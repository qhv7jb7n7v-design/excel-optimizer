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
    private static let vocabulary = XMLVocabulary(
        L2Places.texts + L2Places.attributes + silentRoots + grid + [pivotSource, nameAttribute])
    private static let pivotSourceID = vocabulary.id(of: pivotSource)
    private static let nameID = vocabulary.id(of: nameAttribute)
    private static let places = L2Places.Lookup(vocabulary)
    private static let silentIDs = Set(silentRoots.compactMap(vocabulary.id(of:)))
    private static let gridIDs = Set(grid.compactMap(vocabulary.id(of:)))

    private let names: RemovedNames
    /// nil: the numbers of this part are compared elsewhere.
    private let targets: LinkTargets?
    private let places = MentionReader.places
    private(set) var callsRemovedName = false
    private(set) var leadsElsewhere = false

    init(names: RemovedNames, targets: LinkTargets?) {
        self.names = names
        self.targets = targets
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
        }
        if element.attributeCount > 0 {
            for name in places.attributes {
                if let value = element.attribute(name) { look(at: value) }
            }
        }
        return directive
    }

    func text(_ value: String, of name: XMLNameID?, depth: Int) -> XMLDirective {
        look(at: value)
        return directive
    }

    private var directive: XMLDirective {
        (callsRemovedName || names.isEmpty) && (leadsElsewhere || targets == nil) ? .stop : .proceed
    }

    private func look(at formula: String) {
        var formula = formula
        formula.withUTF8 { bytes in
            if !callsRemovedName, !names.isEmpty, names.areCalled(in: bytes) { callsRemovedName = true }
            if !leadsElsewhere, let targets, !targets.keepsAll(in: bytes) { leadsElsewhere = true }
        }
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
    private(set) var callsRemovedName = false

    init(names: RemovedNames) {
        self.names = names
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
        callsRemovedName = [place, Self.decoded(place)].contains { $0.withUnsafeBufferPointer(names.areCalled) }
        return callsRemovedName ? .stop : .proceed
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
