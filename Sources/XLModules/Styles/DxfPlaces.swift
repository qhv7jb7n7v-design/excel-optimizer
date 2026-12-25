// Where a workbook may point at a differential format (O-06, 2.1; design 5.2, 6.1). The table is closed: any other
// attribute that ends in `DxfId` is a reference of an unknown kind.

import Foundation
import XLCore
import XLPackage

/// The kinds of references the report A-04 counts.
enum DxfReferenceKind: String, Sendable, CaseIterable {
    case cfRule, filter, table, pivotFormat, tableStyle, slicerStyle, timelineStyle
}

/// The references of one part, or of several.
struct DxfUses: Sendable, Equatable {
    /// More different numbers than a list can hold are not kept one by one: they are out of its range anyway.
    static let numberLimit = 1 << 17

    /// By kind, then by number: how often.
    var counts: [DxfReferenceKind: [Int: Int]] = [:]
    /// Values that are no number, or past `numberLimit` different ones.
    var unreadable = 0
    /// Attributes that end in `DxfId` and are not in the table.
    var unknown = 0

    /// Every attribute these figures stand for.
    var total: Int {
        counts.values.reduce(unreadable + unknown) { $0 + $1.values.reduce(0, +) }
    }

    mutating func add(_ kind: DxfReferenceKind, _ text: String) {
        guard let number = XMLValues.uint32(text).map(Int.init) else {
            unreadable += 1
            return
        }
        if counts[kind]?[number] == nil, (counts[kind]?.count ?? 0) >= Self.numberLimit {
            unreadable += 1
        } else {
            counts[kind, default: [:]][number, default: 0] += 1
        }
    }

    mutating func add(_ other: DxfUses) {
        for (kind, numbers) in other.counts {
            counts[kind, default: [:]].merge(numbers, uniquingKeysWith: +)
        }
        unreadable += other.unreadable
        unknown += other.unknown
    }
}

/// The table of places: what the root of the part is, which element, which attribute.
enum DxfPlaces {
    enum Root: Sendable { case worksheet, table, pivotTable, styles }

    private static let tableAttributes: Set<String> = [
        "dataDxfId", "headerRowDxfId", "totalsRowDxfId", "headerRowBorderDxfId", "tableBorderDxfId",
        "totalsRowBorderDxfId",
    ]
    private static let columnAttributes: Set<String> = ["dataDxfId", "headerRowDxfId", "totalsRowDxfId"]
    private static let single: Set<String> = ["dxfId"]

    static func names(_ name: String) -> Bool {
        name.utf8.count >= 5 && name.lowercased().hasSuffix("dxfid")
    }

    private static let worksheet = XMLName(.spreadsheetML, "worksheet")
    private static let table = XMLName(.spreadsheetML, "table")
    private static let pivot = XMLName(.spreadsheetML, "pivotTableDefinition")
    private static let styleSheet = XMLName(.spreadsheetML, "styleSheet")

    private static let elements: [(name: XMLName, roots: Set<Root>, kind: DxfReferenceKind, attributes: Set<String>)] =
        [
            (XMLName(.spreadsheetML, "cfRule"), [.worksheet], .cfRule, single),
            (XMLName(.spreadsheetML, "colorFilter"), [.worksheet, .table], .filter, single),
            (XMLName(.spreadsheetML, "sortCondition"), [.worksheet, .table], .filter, single),
            (table, [.table], .table, tableAttributes),
            (XMLName(.spreadsheetML, "tableColumn"), [.table], .table, columnAttributes),
            (XMLName(.spreadsheetML, "format"), [.pivotTable], .pivotFormat, single),
            (XMLName(.spreadsheetML, "tableStyleElement"), [.styles], .tableStyle, single),
            (XMLName(.spreadsheetML2009, "slicerStyleElement"), [.styles], .slicerStyle, single),
            (XMLName(.spreadsheetML2010, "timelineStyleElement"), [.styles], .timelineStyle, single),
        ]

    /// What may point at a format in `styles.xml`.
    static let styleElements = elements.filter { $0.roots.contains(.styles) }.map(\.name)

    private static let vocabulary = XMLVocabulary([worksheet, pivot, styleSheet] + elements.map(\.name))

    /// The references of one XML part. `isStyles`: the part the workbook names as its styles; the list of another
    /// part with such a root is numbered apart. `words`: how often `dxfid` stands in its bytes, if that is known.
    static func read(
        _ part: PartName, of package: any ReadOnlyPackage, isStyles: Bool, words: Int?, limits: ReadLimits
    ) throws -> DxfUses {
        if let words {
            if words == 0 { return DxfUses() }
            // as many words as references in their places: there is no other one, and no need to look at the
            // attributes of a million other elements
            let uses = try read(part, of: package, isStyles: isStyles, onlyPlaces: true, limits: limits)
            if uses.total == words { return uses }
        }
        return try read(part, of: package, isStyles: isStyles, onlyPlaces: false, limits: limits)
    }

    private static func read(
        _ part: PartName, of package: any ReadOnlyPackage, isStyles: Bool, onlyPlaces: Bool, limits: ReadLimits
    ) throws -> DxfUses {
        var uses = DxfUses()
        var root: Root?
        let roots: [(XMLNameID?, Root)] = [
            (vocabulary.id(of: worksheet), .worksheet), (vocabulary.id(of: table), .table),
            (vocabulary.id(of: pivot), .pivotTable), (vocabulary.id(of: styleSheet), .styles),
        ]
        let handler = ElementStream(vocabulary: vocabulary) { _, element in
            if element.depth == 0, let name = element.name {
                root = roots.first { $0.0 == name }?.1
                if root == .styles, !isStyles { root = nil }
            }
            if element.attributeCount > 0, !onlyPlaces || element.name != nil {
                uses.add(element, root: root, in: vocabulary)
            }
            return .proceed
        }
        _ = try readXML(package.stream(part), vocabulary: vocabulary, limits: limits, handler: handler)
        return uses
    }

    fileprivate static func place(
        _ name: XMLNameID?, _ root: Root?, in vocabulary: XMLVocabulary
    ) -> (kind: DxfReferenceKind, attributes: Set<String>)? {
        guard let name, let root,
            let place = elements.first(where: { vocabulary.id(of: $0.name) == name }), place.roots.contains(root)
        else { return nil }
        return (place.kind, place.attributes)
    }
}

extension DxfUses {
    /// The references of one element under `root`. `vocabulary`: the one its name was read with.
    mutating func add(_ element: borrowing XMLStartElement, root: DxfPlaces.Root?, in vocabulary: XMLVocabulary) {
        let name = element.name
        element.forEachNamedAttribute { local, uri, value in
            guard DxfPlaces.names(local) else { return }
            if uri == nil, let place = DxfPlaces.place(name, root, in: vocabulary), place.attributes.contains(local) {
                add(place.kind, value)
            } else {
                unknown += 1
            }
        }
    }
}

/// A word in small letters looked for in either case. `memchr` goes to its rarest letter, the rest is compared there.
struct AnchoredWord: Sendable {
    /// An attribute called so may name a style: `StyleNamePlace`.
    static let style = AnchoredWord("style", rarest: 2)
    static let xmlns = AnchoredWord("xmlns", rarest: 0)
    /// An attribute that ends so points at a differential format.
    static let dxfID = AnchoredWord("dxfid", rarest: 1)

    /// `CELL` and `GET.CELL`, `GET.DOCUMENT` and the like.
    static let cell = AnchoredWord("cell", rarest: 0)
    static let get = AnchoredWord("get.", rarest: 0)

    private let word: [UInt8]
    private let anchor: Int

    var count: Int { word.count }

    private init(_ word: StaticString, rarest: Int) {
        self.word = word.withUTF8Buffer { Array($0) }
        anchor = rarest
    }

    func isIn(_ bytes: UnsafeRawBufferPointer, from first: Int = 0) -> Bool {
        var found = false
        forEach(in: bytes, from: first) { _ in
            found = true
            return false
        }
        return found
    }

    func occurrences(in bytes: UnsafeRawBufferPointer) -> Int {
        var found = 0
        forEach(in: bytes, from: 0) { _ in
            found += 1
            return true
        }
        return found
    }

    /// `body` gets where the word begins and answers whether to go on. Not in the order of the bytes: the places of
    /// one case of the rarest letter come before those of the other.
    func forEach(in bytes: UnsafeRawBufferPointer, from first: Int, _ body: (Int) -> Bool) {
        guard let base = bytes.baseAddress, bytes.count - first >= word.count else { return }
        let last = bytes.count - word.count + anchor
        for letter in [word[anchor], word[anchor] & ~0x20] {
            var position = first + anchor
            while position <= last, let next = memchr(base + position, Int32(letter), last - position + 1) {
                position = base.distance(to: UnsafeRawPointer(next))
                let begin = position - anchor
                if word.indices.allSatisfy({ bytes[begin + $0] | 0x20 == word[$0] }), !body(begin) { return }
                position += 1
            }
        }
    }
}

/// Counts `dxfid` in either case in the bytes of one part; zero bytes are dropped, so UTF-16 reads as UTF-8. Every
/// attribute that ends in `DxfId` is one such place: a part with no more of them than known references has no other.
struct DxfWordCounter {
    private static let word = AnchoredWord.dxfID
    private static let kept = word.count - 1

    /// The last bytes seen, zeros dropped: a word may lie across two pieces.
    private var tail: [UInt8] = []
    private(set) var count = 0

    mutating func feed(_ bytes: UnsafeRawBufferPointer) {
        guard let base = bytes.baseAddress else { return }
        if memchr(base, 0, bytes.count) == nil {
            search(bytes)
        } else {
            let narrow = bytes.filter { $0 != 0 }
            narrow.withUnsafeBytes { search($0) }
        }
    }

    private mutating func search(_ bytes: UnsafeRawBufferPointer) {
        // the words that begin in the tail, then those that lie in the piece
        var joint = tail
        joint.append(contentsOf: bytes.prefix(Self.kept))
        let across = joint.withUnsafeBytes { Self.word.occurrences(in: $0) }
        count += across + Self.word.occurrences(in: bytes)
        tail.append(contentsOf: bytes.suffix(Self.kept))
        if tail.count > Self.kept { tail.removeFirst(tail.count - Self.kept) }
    }
}

/// Hands the bytes on and counts `dxfid` in them.
final class DxfWordSource: ByteSource {
    private let source: any ByteSource
    private var counter = DxfWordCounter()

    var count: Int { counter.count }

    init(_ source: some ByteSource) {
        self.source = source
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
        let count = try source.read(into: buffer)
        if count > 0 { counter.feed(UnsafeRawBufferPointer(rebasing: buffer[..<count])) }
        return count
    }
}
