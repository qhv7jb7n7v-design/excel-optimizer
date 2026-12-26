import Foundation

@testable import XLCore

// Every way to spoil one XML part in one place, found by a reader of its own: none of our parsers says here what a part
// consists of.

/// One element of a part, by its bytes.
struct TamperedElement {
    struct Attribute {
        let name: String
        /// With the blank before it.
        let whole: Range<Int>
        let value: Range<Int>
    }

    let name: String
    /// From the root, which is not in it: the names without prefixes and the numbers among all children.
    let path: [NodeStep]
    var whole: Range<Int>
    /// Without the end of the tag: `>` or `/>` is at its upper bound.
    let tag: Range<Int>
    let isEmpty: Bool
    let attributes: [Attribute]
    /// Between the tags, when there is no element inside.
    var text: Range<Int>?
    var children: [Int] = []
    let parent: Int?

    var local: String { String(name.split(separator: ":").last ?? "") }
}

struct Tampering {
    let what: String
    let range: Range<Int>
    let bytes: [UInt8]

    init(_ what: String, _ range: Range<Int>, _ text: String) { self.init(what, range, Array(text.utf8)) }

    init(_ what: String, _ range: Range<Int>, _ bytes: [UInt8]) {
        self.what = what
        self.range = range
        self.bytes = bytes
    }

    func made(in part: [UInt8]) -> [UInt8] {
        var part = part
        part.replaceSubrange(range, with: bytes)
        return part
    }

    /// In the order of the part. Empty for a part that is not XML in UTF-8.
    static func elements(_ part: [UInt8]) -> [TamperedElement] {
        func byte(_ character: Character) -> UInt8 { character.asciiValue ?? 0 }
        let (open, close, slash) = (byte("<"), byte(">"), byte("/"))
        func isBlank(_ byte: UInt8) -> Bool { [9, 10, 13, 32].contains(byte) }
        var elements: [TamperedElement] = []
        var way: [Int] = []
        var index = part.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
        guard index < part.count, part[index] == open else { return [] }
        while index < part.count {
            guard part[index] == open, index + 1 < part.count else {
                index += 1
                continue
            }
            if part[index + 1] == byte("?") || part[index + 1] == byte("!") {
                let isComment = part[index...].starts(with: Array("<!--".utf8))
                let end = Array((isComment ? "-->" : ">").utf8)
                while index < part.count, !part[index...].starts(with: end) { index += 1 }
                index += end.count
                continue
            }
            if part[index + 1] == slash {
                guard let last = way.popLast() else { return [] }
                let end = (part[index...].firstIndex(of: close) ?? part.count - 1) + 1
                if elements[last].children.isEmpty { elements[last].text = elements[last].tag.upperBound + 1..<index }
                elements[last].whole = elements[last].whole.lowerBound..<end
                index = end
                continue
            }
            let start = index
            index += 1
            while !isBlank(part[index]), part[index] != close, part[index] != slash { index += 1 }
            let name = String(decoding: part[(start + 1)..<index], as: UTF8.self)
            var attributes: [TamperedElement.Attribute] = []
            while part[index] != close, part[index] != slash {
                let before = index
                while isBlank(part[index]) { index += 1 }
                guard part[index] != close, part[index] != slash else { break }
                let first = index
                while part[index] != byte("=") { index += 1 }
                let attribute = String(decoding: part[first..<index], as: UTF8.self).trimmingCharacters(
                    in: .whitespaces)
                while part[index] != byte("\""), part[index] != byte("'") { index += 1 }
                let quote = part[index]
                let value = index + 1
                index += 1
                while part[index] != quote { index += 1 }
                index += 1
                attributes.append(.init(name: attribute, whole: before..<index, value: value..<(index - 1)))
            }
            let tag = start..<index
            let isEmpty = part[index] == slash
            index += isEmpty ? 2 : 1
            let local = String(name.split(separator: ":").last ?? "")
            let path = way.last.map { elements[$0].path + [NodeStep(local, elements[$0].children.count)] } ?? []
            if let parent = way.last { elements[parent].children.append(elements.count) }
            elements.append(
                TamperedElement(
                    name: name, path: path, whole: start..<index, tag: tag, isEmpty: isEmpty, attributes: attributes,
                    text: nil, parent: way.last))
            if !isEmpty { way.append(elements.count - 1) }
        }
        return way.isEmpty ? elements : []
    }

    /// One change each. None of them leaves the part as it was.
    static func all(of part: [UInt8]) -> [Tampering] {
        let elements = elements(part)
        var all: [Tampering] = []
        for (number, element) in elements.enumerated() {
            let place = "\(element.path.map { "\($0.name)[\($0.index)]" }.joined(separator: "/")) \(element.name)"
            let end = element.tag.upperBound
            for attribute in element.attributes {
                let at = "\(place)@\(attribute.name)"
                all.append(Tampering("longer \(at)", attribute.value.upperBound..<attribute.value.upperBound, "1"))
                if !attribute.name.hasPrefix("xmlns") {
                    all.append(Tampering("no \(at)", attribute.whole, ""))
                    if !attribute.value.isEmpty { all.append(Tampering("empty \(at)", attribute.value, "")) }
                }
            }
            all.append(Tampering("attribute \(place)", end..<end, " tampered=\"1\""))
            if let parent = element.parent {
                let whole = Array(part[element.whole])
                all.append(Tampering("no \(place)", element.whole, ""))
                all.append(Tampering("twice \(place)", element.whole.upperBound..<element.whole.upperBound, whole))
                let siblings = elements[parent].children
                if let own = siblings.firstIndex(of: number), own + 1 < siblings.count {
                    let next = elements[siblings[own + 1]].whole
                    let other = Array(part[next])
                    if other != whole {
                        let between = Array(part[element.whole.upperBound..<next.lowerBound])
                        all.append(
                            Tampering(
                                "swap \(place)", element.whole.lowerBound..<next.upperBound, other + between + whole))
                    }
                }
            }
            if element.isEmpty {
                all.append(Tampering("text \(place)", end..<(end + 2), ">1</\(element.name)>"))
            } else {
                all.append(Tampering("child \(place)", (end + 1)..<(end + 1), "<\(element.name)/>"))
                if let text = element.text {
                    all.append(Tampering("longer text \(place)", text.upperBound..<text.upperBound, "1"))
                    if !text.isEmpty { all.append(Tampering("no text \(place)", text, "")) }
                }
            }
        }
        return all
    }
}
