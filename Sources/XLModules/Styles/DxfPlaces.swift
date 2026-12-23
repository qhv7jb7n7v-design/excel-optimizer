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

    private static let vocabulary = XMLVocabulary([worksheet, pivot, styleSheet] + elements.map(\.name))

    /// The references of one XML part. `isStyles`: the part the workbook names as its styles; the list of another
    /// part with such a root is numbered apart.
    static func read(
        _ part: PartName, of package: any ReadOnlyPackage, isStyles: Bool, limits: ReadLimits
    ) throws -> DxfUses {
        var uses = DxfUses()
        var root: Root?
        let ids = elements.map { vocabulary.id(of: $0.name) }
        let roots: [(XMLNameID?, Root)] = [
            (vocabulary.id(of: worksheet), .worksheet), (vocabulary.id(of: table), .table),
            (vocabulary.id(of: pivot), .pivotTable), (vocabulary.id(of: styleSheet), .styles),
        ]
        let handler = ElementStream(vocabulary: vocabulary) { _, element in
            if element.depth == 0, let name = element.name {
                root = roots.first { $0.0 == name }?.1
                if root == .styles, !isStyles { root = nil }
            }
            guard element.attributeCount > 0 else { return .proceed }
            let place = element.name.flatMap { name in ids.firstIndex(of: name) }.map { elements[$0] }
            element.forEachNamedAttribute { local, uri, value in
                guard names(local) else { return }
                if uri == nil, let place, let root, place.roots.contains(root), place.attributes.contains(local) {
                    uses.add(place.kind, value)
                } else {
                    uses.unknown += 1
                }
            }
            return .proceed
        }
        _ = try readXML(package.stream(part), vocabulary: vocabulary, limits: limits, handler: handler)
        return uses
    }
}

/// Counts `dxfid` in either case in the bytes of one part; zero bytes are dropped, so UTF-16 reads as UTF-8. Every
/// attribute that ends in `DxfId` is one such place: a part with no more of them than known references has no other.
struct DxfWordCounter {
    private static let word = Array("dxfid".utf8)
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
        let across = joint.withUnsafeBytes { Self.words(in: $0) }
        count += across + Self.words(in: bytes)
        tail.append(contentsOf: bytes.suffix(Self.kept))
        if tail.count > Self.kept { tail.removeFirst(tail.count - Self.kept) }
    }

    /// `f` is rare in the markup of a sheet: `memchr` goes to it, the rest is compared there.
    private static func words(in raw: UnsafeRawBufferPointer) -> Int {
        let anchor = 2
        var found = 0
        guard let base = raw.baseAddress, raw.count >= word.count else { return found }
        let last = raw.count - word.count + anchor
        for letter in [word[anchor], word[anchor] & ~0x20] {
            var position = anchor
            while position <= last {
                guard let next = memchr(base + position, Int32(letter), last - position + 1) else { break }
                position = base.distance(to: UnsafeRawPointer(next))
                let begin = position - anchor
                if word.indices.allSatisfy({ raw[begin + $0] | 0x20 == word[$0] }) { found += 1 }
                position += 1
            }
        }
        return found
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
