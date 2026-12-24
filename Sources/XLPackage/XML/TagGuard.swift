import CXML
import Foundation

/// Finds a tag past the limits before libxml2 gets its end (ADR-0009, item 1). libxml2 parses a tag in one call that
/// cannot be cancelled and compares its attributes pairwise.
///
/// It reads almost nothing: "<" may stand neither in an attribute value nor in text, so a long tag is a long stretch
/// without "<", and a look back from every `stride`-th byte finds any. Only such a stretch, and the last tag of
/// a chunk, are read byte by byte. Comments, CDATA and processing instructions may hold "<" and are stepped over.
/// Where this reading and libxml2 could disagree, the XML is broken and libxml2 stops at that place itself.
struct TagGuard {
    private enum Mode {
        case content
        case opening(Int)  // after "<": how many bytes of "<!--" or "<![CDATA[" are matched, see `open`
        case tag
        case skipping(UInt8)  // to the terminator: the byte before its ">", which comes twice but for "?>"
    }

    private enum Width {
        case one
        case two(low: Int)  // UTF-16: which byte of a unit is the low one
    }

    private static let most = Int.max / 8  // of any limit: no overflow below
    private static let less = UInt8(ascii: "<")
    private static let greater = UInt8(ascii: ">")
    private static let bang = UInt8(ascii: "!")
    private static let question = UInt8(ascii: "?")
    private static let comment = Array("!--".utf8)
    private static let characterData = Array("![CDATA[".utf8)

    private let maxLength: Int
    private let maxAttributes: Int
    /// At least two. No tag of this length or shorter is past a limit: every value has two quotes, even in broken XML.
    private let stride: Int
    private let width: Width

    private var mode = Mode.content
    private var isCharacterData = false  // `opening` past "!": which of the two it is
    private var length = 0  // of the open tag so far, in characters of one or two bytes
    private var attributes = 0
    private var quote: UInt8 = 0
    private var beforeLast: UInt8 = 0  // the two bytes before the next one, while skipping
    private var last: UInt8 = 0
    private var half: UInt8?  // the first byte of a UTF-16 unit cut by the end of a chunk
    private var narrow: [UInt8] = []

    /// `head`: the first bytes of the part, four at least if it has them.
    init(limits: ReadLimits, head: UnsafeRawBufferPointer) {
        // from 2 and 1 on `stride` is at least two, without which `suspect` would not move
        maxLength = min(max(limits.maxXMLTagBytes, 2), Self.most)
        maxAttributes = min(max(limits.maxXMLTagAttributes, 1), Self.most)
        stride = min(maxLength, maxAttributes * 2 + 1)
        width =
            switch (head.count > 1 ? head[0] : 0, head.count > 1 ? head[1] : 0) {
            case (0xFF, 0xFE), (0x3C, 0x00): .two(low: 0)
            case (0xFE, 0xFF), (0x00, 0x3C): .two(low: 1)
            default: .one
            }
    }

    /// The same for a part in an encoding whose bytes are not those of ASCII or UTF-16 (UTF-7, EBCDIC), where `scan` sees
    /// nothing: libxml2 has turned them into UTF-8 and keeps a tag without its end. Looked at once a chunk, so
    /// a tag may be past the limits by a chunk.
    static func isPastLimits(unread context: xmlParserCtxtPtr, _ limits: ReadLimits) -> Bool {
        // CDATA is handed on in pieces: what is left of it may start with any byte
        guard context.pointee.instate != XML_PARSER_CDATA_SECTION, let input = context.pointee.input,
            let from = input.pointee.cur, let to = input.pointee.end
        else {
            return false
        }
        // a character of UTF-16 takes up to three bytes here: a tag `scan` lets through stays let through
        var wide = limits
        wide.maxXMLTagBytes = min(limits.maxXMLTagBytes, most) * 3
        let unread = UnsafeRawBufferPointer(start: from, count: max(from.distance(to: to), 0))
        var tags = TagGuard(limits: wide, head: unread)
        guard unread.count >= tags.stride, unread[0] == less else { return false }
        return tags.scan(unread) != nil
    }

    /// Reads the next chunk. Returns nil while every tag is within the limits; else the offset in the chunk where the
    /// first tag past them starts, 0 if that was in an earlier chunk. Nothing may be read after that.
    mutating func scan(_ chunk: UnsafeRawBufferPointer) -> Int? {
        guard case .two(let low) = width else { return scan(bytes: chunk.bindMemory(to: UInt8.self)) }
        // one byte per unit; what is not ASCII becomes 0x80, which means nothing here
        let carried = half == nil ? 0 : 1
        narrow.removeAll(keepingCapacity: true)
        var index = 0
        while index < chunk.count {
            guard let first = half else {
                half = chunk[index]
                index += 1
                continue
            }
            let (lowByte, highByte) = low == 0 ? (first, chunk[index]) : (chunk[index], first)
            narrow.append(highByte == 0 && lowByte < 0x80 ? lowByte : 0x80)
            half = nil
            index += 1
        }
        let units = narrow
        return units.withUnsafeBufferPointer { scan(bytes: $0) }.map { max($0 * 2 - carried, 0) }
    }

    private mutating func scan(bytes: UnsafeBufferPointer<UInt8>) -> Int? {
        let count = bytes.count
        var index = 0
        var start = 0  // of the open tag
        var nextBang = -1
        var nextQuestion = -1
        while index < count {
            switch mode {
            case .tag:
                guard let next = readTag(bytes, from: index, start: &start) else { return start }
                index = next
            case .opening(let matched):
                open(bytes[index], matched, &index)
            case .skipping(let mark):
                index = skip(bytes, from: index, mark)
            case .content:
                if nextBang < index { nextBang = Self.markup(Self.bang, in: bytes, from: index) }
                if nextQuestion < index { nextQuestion = Self.markup(Self.question, in: bytes, from: index) }
                let end = min(nextBang, nextQuestion)
                if let tag = suspect(in: bytes, from: index, to: end) {
                    start = tag
                    index = tag + 1
                } else if end < count {
                    start = end
                    index = end + 1
                } else {
                    return nil
                }
                mode = .opening(0)
                length = 1
                attributes = 0
                quote = 0
            }
        }
        return nil
    }

    /// Where "<" with `mark` right after it stands at or after `from`; the end if nowhere. A "<" that ends the chunk is
    /// not found here: `suspect` returns it.
    private static func markup(_ mark: UInt8, in bytes: UnsafeBufferPointer<UInt8>, from: Int) -> Int {
        guard let base = bytes.baseAddress else { return 0 }
        var index = from + 1
        while index < bytes.count, let found = memchr(base + index, Int32(mark), bytes.count - index) {
            let place = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(found))
            if bytes[place - 1] == less { return place - 1 }
            index = place + 1
        }
        return bytes.count
    }

    /// The first "<" with no other one in the `stride` bytes after it, or the last one of the chunk, whose tag may go
    /// on in the next.
    private func suspect(in bytes: UnsafeBufferPointer<UInt8>, from: Int, to end: Int) -> Int? {
        var known = from - 1
        var isTag = false
        while true {
            let probe = min(known + stride, end)
            var index = probe - 1
            while index > known, bytes[index] != Self.less { index -= 1 }
            if index > known {
                known = index
                isTag = true
            } else if probe < end {
                if isTag { return known }
                known = probe - 1  // text, no tag before it
            }
            if probe == end { return isTag && end == bytes.count ? known : nil }
        }
    }

    /// One byte after "<". `index` moves on unless the byte is one of a tag.
    private mutating func open(_ byte: UInt8, _ matched: Int, _ index: inout Int) {
        if matched == 0, byte == Self.question { return startSkipping(to: Self.question, &index) }
        if matched == 1 { isCharacterData = byte == Self.characterData[1] }
        let word = matched > 0 && isCharacterData ? Self.characterData : Self.comment
        guard byte == word[matched] else {
            mode = .tag
            return
        }
        if matched + 1 < word.count {
            mode = .opening(matched + 1)
            length += 1
            index += 1
        } else {
            startSkipping(to: isCharacterData ? UInt8(ascii: "]") : UInt8(ascii: "-"), &index)
        }
    }

    private mutating func startSkipping(to mark: UInt8, _ index: inout Int) {
        mode = .skipping(mark)
        (beforeLast, last) = (0, 0)
        index += 1
    }

    /// The index after the terminator, or the end of the chunk.
    private mutating func skip(_ bytes: UnsafeBufferPointer<UInt8>, from: Int, _ mark: UInt8) -> Int {
        guard let base = bytes.baseAddress else { return from }
        func byte(_ place: Int) -> UInt8 {
            place >= from ? bytes[place] : place == from - 1 ? last : beforeLast
        }
        var index = from
        while index < bytes.count, let found = memchr(base + index, Int32(Self.greater), bytes.count - index) {
            let place = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(found))
            if byte(place - 1) == mark, mark == Self.question || byte(place - 2) == mark {
                mode = .content
                return place + 1
            }
            index = place + 1
        }
        (beforeLast, last) = (byte(bytes.count - 2), byte(bytes.count - 1))
        return bytes.count
    }

    /// Reads the open tag on, to its ">" or the end of the chunk. nil: it is past a limit.
    private mutating func readTag(_ bytes: UnsafeBufferPointer<UInt8>, from: Int, start: inout Int) -> Int? {
        var index = from
        while index < bytes.count {
            let byte = bytes[index]
            if byte == Self.less {  // broken XML, or the inside of a DTD, which is refused anyway
                start = index
                mode = .opening(0)
                (length, attributes, quote) = (1, 0, 0)
                return index + 1
            }
            length += 1
            guard length <= maxLength else { return nil }
            if quote != 0 {
                if byte == quote { quote = 0 }
            } else if byte == Self.greater {
                mode = .content
                return index + 1
            } else if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") {
                quote = byte
                attributes += 1
                guard attributes <= maxAttributes else { return nil }
            }
            index += 1
        }
        return index
    }
}
