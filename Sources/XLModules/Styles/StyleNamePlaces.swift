// Where the name of a cell style may stand outside `cellStyles`. ECMA-376 Part 1 has nine such attributes: six
// `…CellStyle` of a table and its columns (18.5.1.2, 18.5.1.3), `pageStyle`, `pivotTableStyle` and `vacatedStyle` of a
// pivot table (18.10.1.73). They are not listed here: a newer version of Excel may have a tenth. An attribute called
// after a style holds a name unless it is known to hold something else, and in markup that is not of Office at all
// every value and every text may be one. The check of the copy has the same rule in its own words (`L2StyleSheet`).

import XLCore
import XLPackage

enum StyleNamePlace {
    /// Attributes called after a style that is no cell style: the number of a format, a line, CSS, the look of a slicer
    /// (`style`), the icon of a message, a switch, the default looks of tables, pivot tables, slicers and timelines.
    static let otherStyles: Set<String> = [
        "style", "errorStyle", "applyStyles", "defaultTableStyle", "defaultPivotStyle", "defaultSlicerStyle",
        "defaultTimelineStyle",
    ]

    /// Markup of Office and what it borrows: here a name stands only in an attribute called after a style.
    static let officeNamespaces = [
        "http://schemas.openxmlformats.org/", "http://purl.oclc.org/ooxml/", "http://schemas.microsoft.com/",
        "urn:schemas-microsoft-com:", "http://purl.org/dc/", "http://www.w3.org/",
    ]

    static func isAttribute(_ localName: String) -> Bool {
        localName.utf8.count >= 5 && !otherStyles.contains(localName) && localName.lowercased().contains("style")
    }

    static func isOffice(_ namespace: some Collection<UInt8>) -> Bool {
        officeNamespaces.contains { namespace.starts(with: $0.utf8) }
    }

    /// What the bytes around a word say.
    enum Answer: Equatable {
        case no, yes
        /// The bytes end too early. The first one that is needed to look again.
        case open(from: Int)
    }

    /// Longer names and namespaces are not told apart: they count.
    private static let longest = 512

    /// Whether `style` at `place` belongs to such an attribute. `isCut`: bytes before the first one are gone.
    static func attribute(at place: Int, in bytes: UnsafeRawBufferPointer, isCut: Bool) -> Answer {
        var start = place
        while start > 0, isNameByte(bytes[start - 1]), place - start < longest { start -= 1 }
        if start == 0 ? isCut : place - start == longest { return .yes }
        var end = place + 5
        while end < bytes.count, isNameByte(bytes[end]), end - place < longest { end += 1 }
        if end - place >= longest { return .yes }
        let sign = skipBlanks(from: end, in: bytes)
        // one byte more to the left: the next look has to see that the name begins here
        guard sign < bytes.count else { return .open(from: max(start - 1, 0)) }
        guard bytes[sign] == UInt8(ascii: "=") else { return .no }
        return otherStyles.contains(String(decoding: bytes[start..<end], as: UTF8.self)) ? .no : .yes
    }

    /// Whether `xmlns` at `place` declares a namespace that is not of Office; nil: it declares nothing.
    static func declaration(at place: Int, in bytes: UnsafeRawBufferPointer) -> Answer? {
        var end = place + 5
        if end < bytes.count, bytes[end] == UInt8(ascii: ":") {
            end += 1
            while end < bytes.count, isNameByte(bytes[end]), end - place < longest { end += 1 }
            if end - place >= longest { return .yes }
        }
        end = skipBlanks(from: end, in: bytes)
        guard end < bytes.count else { return .open(from: place) }
        guard bytes[end] == UInt8(ascii: "=") else { return nil }
        end = skipBlanks(from: end + 1, in: bytes)
        guard end < bytes.count else { return .open(from: place) }
        let quote = bytes[end]
        guard quote == UInt8(ascii: "\"") || quote == UInt8(ascii: "'") else { return nil }
        let value = bytes[(end + 1)...].prefix(longest).prefix { $0 != quote }
        guard value.count < longest else { return .yes }
        guard value.endIndex < bytes.count else { return .open(from: place) }
        return isOffice(value) ? .no : .yes
    }

    private static func skipBlanks(from first: Int, in bytes: UnsafeRawBufferPointer) -> Int {
        var index = first
        while index < bytes.count, StyleNameCall.isBlank(bytes[index]) { index += 1 }
        return index
    }

    /// The name of an attribute without its prefix.
    private static func isNameByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
            UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "_"), UInt8(ascii: "-"), UInt8(ascii: "."), 0x80...:
            true
        default: false
        }
    }
}

/// Collects the names of styles a part speaks of, of those in `wanted`, all by `StyleNameForms`.
final class StyleNameReader: XMLEventHandler {
    private let wanted: Set<String>
    private(set) var names: Set<String> = []
    /// Of the open elements: whether each is not of Office. One without a namespace is not.
    private var isForeign: [Bool] = []

    init(wanted: Set<String>) {
        self.wanted = wanted
    }

    var wantsTextRuns: Bool { isForeign.last == true }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        let isForeign =
            switch element.namespace {
            case nil, .other: true
            default: false
            }
        self.isForeign.append(isForeign)
        guard element.attributeCount > 0 else { return .proceed }
        element.forEachNamedAttribute { local, namespace, value in
            if isForeign || StyleNamePlace.isAttribute(local)
                || namespace.map({ !StyleNamePlace.isOffice($0.utf8) }) == true
            {
                note(value)
            }
        }
        return .proceed
    }

    func textRun(_ value: String, depth: Int) -> XMLDirective {
        if isForeign.last == true { note(value) }
        return .proceed
    }

    func end(_ name: XMLNameID?, depth: Int) -> XMLDirective {
        isForeign.removeLast()
        return .proceed
    }

    private func note(_ text: String) {
        names.formUnion(StyleNameForms.of(text).intersection(wanted))
    }
}
