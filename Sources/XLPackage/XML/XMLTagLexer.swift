/// Byte offsets of the tags of a UTF-8 XML part, for `XMLSplice` (design 2.2, section 2.4, decision B).
///
/// A finite automaton over the raw bytes libxml2 parses. It knows only what a well-formed document without a
/// DTD may contain: the XML declaration and other processing instructions, comments, CDATA sections, start,
/// end and empty-element tags, attribute values in `"` or `'` (they never contain `<`, XML 1.0 §2.3, AttValue).
/// It checks no well-formedness of its own: libxml2 does, and `XMLSplice` compares every start tag with the
/// SAX2 event of the same number. Anything the lexer does not expect (`<!DOCTYPE`, a stray `<`) fails it.
///
/// Memory: one record per start tag that SAX2 has not taken yet (one chunk of input at most); names and
/// attributes are kept only for tags whose local name is one of `interestingNames`, and of those only the
/// attributes whose local name is in `interestingAttributes`.
struct XMLTagLexer {
    /// One start tag, in document order. `ordinal` is its number among all start tags, from 0.
    struct Tag {
        let ordinal: Int
        let depth: Int
        /// Index in `interestingNames`, nil for any other tag.
        let interest: Int?
    }

    /// A start tag whose local name is interesting: everything a splice needs.
    struct Detail {
        var prefix: [UInt8]
        var localName: [UInt8]
        var start: Int64  // the "<"
        var end: Int64?  // after the ">" of "/>" or of the end tag; nil until seen
        var attributes: [Attribute]
        var overflow: Bool  // an attribute value was longer than the limit: the tag cannot be checked
    }

    struct Attribute {
        var prefix: [UInt8]
        var localName: [UInt8]
        var rawValue: [UInt8]  // between the quotes, not decoded
        var start: Int64  // the white space before the name
        var end: Int64  // after the closing quote
    }

    /// What `XMLRewrite` reads in place of `Tag`s: the start tags, end tags and the nodes a rewrite may replace, in
    /// document order. Only in capture mode (`init(…capturesNodes:)`).
    struct Event {
        enum Kind { case start, end, text, cdata, comment }

        let kind: Kind
        /// Start tags: the number among all start tags, from 0.
        let ordinal: Int
        /// Start tags: the depth of the element (root 0); other events: the depth they are at.
        let depth: Int
        /// The first byte of the construct: "<", or the first byte of a text node.
        let start: Int64
        /// Text, CDATA and comments: the bytes between the delimiters, `contentStart..<contentEnd`, never empty.
        let contentStart: Int64
        let contentEnd: Int64
        /// A rewrite may change bytes of this event: text nodes, and start tags whose name is interesting.
        let decisive: Bool
    }

    private enum State {
        case text
        case open  // after "<"
        case bang  // after "<!": "--" or "[CDATA["
        case comment
        case cdata
        case instruction
        case startName
        case inTag  // after the name or an attribute value
        case attributeName
        case beforeEquals
        case afterEquals
        case value(UInt8)
        case slash  // "/" of "/>"
        case endName
        case afterEndName
    }

    let interestingNames: [[UInt8]]
    let interestingAttributes: [[UInt8]]
    private let valueLimit: Int
    /// Capture mode: events instead of tags, every attribute of an interesting tag, the text nodes.
    private let capturesNodes: Bool
    private static let nameLimit = 256  // longer names are never interesting
    private static let attributeLimit = 64  // kept attributes of one tag; more fail the tag if it matches

    private var state = State.text
    private(set) var position: Int64 = 0
    private(set) var failed = false
    private var depth = 0
    private var ordinal = 0
    private var rootSeen = false
    private var rootClosed = false

    // the construct being read
    private var tagStart: Int64 = 0
    private var name: [UInt8] = []
    private var nameTooLong = false
    private var progress = 0  // matched bytes of "--", "[CDATA[", "-->", "]]>", "?>"
    private var detail: Detail?
    private var attribute: Attribute?
    private var keepsAttribute = false
    private var whitespaceStart: Int64?  // start of the white-space run before an attribute name

    /// The XML declaration, when the document starts with one (after a byte order mark at most).
    private(set) var declaration: [UInt8]?
    private var instructionIsDeclaration = false
    private static let declarationLimit = 4 << 10

    // start tags not yet taken by SAX2
    private var queue: [Tag] = []
    private var head = 0
    private(set) var details: [Int: Detail] = [:]
    /// Open interesting elements: (depth, ordinal), innermost last.
    private var openDetails: [(depth: Int, ordinal: Int)] = []

    // capture mode
    private var events: [Event] = []
    private var eventHead = 0
    private var textStart: Int64 = 0  // of the text node being read
    private var textHasContent = false  // a byte that is not white space
    /// A text node, comment or CDATA section longer than `valueLimit`: the part is refused, not truncated.
    private(set) var overflowed = false

    init(
        interestingNames: [[UInt8]], interestingAttributes: [[UInt8]], valueLimit: Int, capturesNodes: Bool = false
    ) {
        self.interestingNames = interestingNames
        self.interestingAttributes = interestingAttributes
        self.valueLimit = valueLimit
        self.capturesNodes = capturesNodes
    }

    // MARK: events (capture mode)

    func peek() -> Event? {
        eventHead < events.count ? events[eventHead] : nil
    }

    mutating func pop() {
        eventHead += 1
        if eventHead >= 4096, eventHead * 2 >= events.count {
            events.removeFirst(eventHead)
            eventHead = 0
        }
    }

    /// Lets a test break the lexer on purpose: `XMLRewrite` must notice.
    mutating func tamperEvents(_ body: (inout [Event], inout [Int: Detail]) -> Void) {
        if eventHead > 0 {
            events.removeFirst(eventHead)
            eventHead = 0
        }
        body(&events, &details)
    }

    /// The first byte the rewrite may still change: everything before it is final. The start of the first
    /// event that can be replaced and is not yet taken, or of the construct being read if it can be.
    var holdOffset: Int64 {
        var hold = position
        var index = eventHead
        while index < events.count {
            if events[index].decisive {
                hold = min(hold, events[index].start)
                break
            }
            index += 1
        }
        switch state {
        case .text:
            hold = min(hold, textStart)
        case .open, .bang, .comment, .cdata, .startName:
            hold = min(hold, tagStart)
        case .inTag, .attributeName, .beforeEquals, .afterEquals, .value, .slash:
            if detail != nil { hold = min(hold, tagStart) }
        case .instruction, .endName, .afterEndName:
            break
        }
        return hold
    }

    private mutating func enterText() {
        textStart = position + 1  // called while the last byte of the construct is the current one
        textHasContent = false
        state = .text
    }

    var tagCount: Int { ordinal }

    /// The next start tag in document order, nil if the lexer has not seen it.
    mutating func next() -> Tag? {
        guard head < queue.count else { return nil }
        let tag = queue[head]
        head += 1
        if head >= 4096, head * 2 >= queue.count {
            queue.removeFirst(head)
            head = 0
        }
        return tag
    }

    /// Drops the detail of a tag that needs no splice.
    mutating func forget(_ ordinal: Int) {
        details[ordinal] = nil
    }

    /// Lets a test break the lexer on purpose: SAX2 must notice.
    mutating func tamper(_ body: (inout [Tag], inout [Int: Detail]) -> Void) {
        body(&queue, &details)
    }

    /// True when the input ended where a document may end.
    var finishedCleanly: Bool {
        if case .text = state { return !failed && depth == 0 && rootSeen } else { return false }
    }

    // MARK: input

    mutating func feed(_ bytes: UnsafeRawBufferPointer) {
        guard !failed else { return }
        let count = bytes.count
        var index = 0
        while index < count {
            // runs that change nothing but the position: text, and attribute values that are not kept
            var stop: UInt8?
            var other: UInt8 = 0x3C  // "<": ends text, and is an error inside a value
            if capturesNodes, case .text = state {
                var next = index
                var content = textHasContent
                while next < count, bytes[next] != 0x3C {
                    if !content, !Self.isSpace(bytes[next]) { content = true }
                    next += 1
                }
                textHasContent = content
                position += Int64(next - index)
                index = next
                // a text node outside the root is white space (or a byte order mark): nothing to replace
                if content, depth > 0, position - textStart > Int64(valueLimit) {
                    overflowed = true
                    failed = true
                    return
                }
                if index == count { return }
                step(bytes[index])
                position += 1
                index += 1
                if failed { return }
                continue
            }
            switch state {
            case .text: stop = 0x3C
            case .value(let quote) where !keepsAttribute:
                stop = quote
            default: break
            }
            if let stop {
                var next = index
                while next < count, bytes[next] != stop, bytes[next] != other { next += 1 }
                position += Int64(next - index)
                index = next
                if index == count { return }
            }
            step(bytes[index])
            position += 1
            index += 1
            if failed { return }
        }
    }

    private static func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    /// A byte that ends a name: white space, "/", ">", "=", "<" and quotes never belong to a name.
    private static func endsName(_ byte: UInt8) -> Bool {
        isSpace(byte) || byte == UInt8(ascii: "/") || byte == UInt8(ascii: ">") || byte == UInt8(ascii: "=")
            || byte == UInt8(ascii: "<") || byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'")
    }

    private mutating func step(_ byte: UInt8) {
        switch state {
        case .text:
            if byte == UInt8(ascii: "<") {
                if capturesNodes { finishText() }
                tagStart = position
                state = .open
            }
        case .open:
            open(byte)
        case .bang:
            bang(byte)
        case .comment:
            // "--" may appear only as the end "-->" (XML 1.0 §2.5); libxml2 rejects the rest
            if byte == UInt8(ascii: "-") {
                progress = min(progress + 1, 2)
            } else if byte == UInt8(ascii: ">"), progress == 2 {
                finishDelimited(.comment, opening: 4)
            } else {
                progress = 0
            }
            if capturesNodes, !overflowed, position - tagStart > Int64(valueLimit) + 6 { overflow() }
        case .cdata:
            if byte == UInt8(ascii: "]") {
                progress = min(progress + 1, 2)
            } else if byte == UInt8(ascii: ">"), progress == 2 {
                finishDelimited(.cdata, opening: 9)
            } else {
                progress = 0
            }
            if capturesNodes, !overflowed, position - tagStart > Int64(valueLimit) + 11 { overflow() }
        case .instruction:
            instruction(byte)
        case .startName:
            if Self.endsName(byte) {
                beginTag()
                inTag(byte)
            } else {
                appendName(byte)
            }
        case .inTag:
            inTag(byte)
        case .attributeName:
            if Self.endsName(byte) {
                endAttributeName()
                if Self.isSpace(byte) {
                    state = .beforeEquals
                } else if byte == UInt8(ascii: "=") {
                    state = .afterEquals
                } else {
                    failed = true
                }
            } else if detail != nil {
                appendName(byte)
            }
        case .beforeEquals:
            if byte == UInt8(ascii: "=") {
                state = .afterEquals
            } else if !Self.isSpace(byte) {
                failed = true
            }
        case .afterEquals:
            if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") {
                state = .value(byte)
            } else if !Self.isSpace(byte) {
                failed = true
            }
        case .value(let quote):
            if byte == quote {
                endAttribute()
                state = .inTag
            } else if byte == UInt8(ascii: "<") {
                failed = true
            } else if keepsAttribute {
                if attribute?.rawValue.count ?? 0 < valueLimit {
                    attribute?.rawValue.append(byte)
                } else {
                    detail?.overflow = true
                    keepsAttribute = false
                }
            }
        case .slash:
            if byte == UInt8(ascii: ">") {
                endStartTag(empty: true)
            } else {
                failed = true
            }
        case .endName:
            if Self.endsName(byte) {
                if Self.isSpace(byte) {
                    state = .afterEndName
                } else if byte == UInt8(ascii: ">") {
                    endTag()
                } else {
                    failed = true
                }
            } else {
                appendName(byte)
            }
        case .afterEndName:
            if byte == UInt8(ascii: ">") {
                endTag()
            } else if !Self.isSpace(byte) {
                failed = true
            }
        }
    }

    private mutating func open(_ byte: UInt8) {
        switch byte {
        case UInt8(ascii: "!"):
            progress = 0
            state = .bang
        case UInt8(ascii: "?"):
            progress = 0
            // the declaration is the very first thing, after a UTF-8 byte order mark at most
            instructionIsDeclaration = (tagStart == 0 || tagStart == 3) && ordinal == 0 && declaration == nil
            if instructionIsDeclaration { declaration = [] }
            state = .instruction
        case UInt8(ascii: "/"):
            resetName()
            state = .endName
        default:
            guard !Self.endsName(byte), !rootClosed else {
                failed = true
                return
            }
            resetName()
            appendName(byte)
            state = .startName
        }
    }

    /// `progress`: 0 — nothing yet, −1 — "<!-", 1… — bytes of "[CDATA[" matched.
    private mutating func bang(_ byte: UInt8) {
        let cdata = Array("[CDATA[".utf8)
        if progress == 0 {
            if byte == UInt8(ascii: "-") {
                progress = -1  // "<!-"
            } else if byte == UInt8(ascii: "[") {
                progress = 1  // "<![" of "[CDATA["
            } else {
                failed = true  // <!DOCTYPE, <!ELEMENT…: no DTD (ADR-0003)
            }
            return
        }
        if progress == -1 {
            guard byte == UInt8(ascii: "-") else {
                failed = true
                return
            }
            progress = 0
            state = .comment
            return
        }
        guard byte == cdata[progress] else {
            failed = true
            return
        }
        progress += 1
        if progress == cdata.count {
            progress = 0
            state = .cdata
        }
    }

    private mutating func instruction(_ byte: UInt8) {
        if byte == UInt8(ascii: ">"), progress == 1 {
            if instructionIsDeclaration, declaration?.isEmpty == false { declaration?.removeLast() }  // the "?"
            instructionIsDeclaration = false
            enterText()
            return
        }
        progress = byte == UInt8(ascii: "?") ? 1 : 0
        if instructionIsDeclaration {
            if declaration?.count ?? 0 < Self.declarationLimit {
                declaration?.append(byte)
            } else {
                failed = true  // a declaration this long is not one Excel or anyone writes
            }
        }
    }

    // MARK: names

    private mutating func resetName() {
        name.removeAll(keepingCapacity: true)
        nameTooLong = false
    }

    private mutating func appendName(_ byte: UInt8) {
        if name.count < Self.nameLimit {
            name.append(byte)
        } else {
            nameTooLong = true
        }
    }

    /// Splits a QName at its first ":" (a namespace-well-formed name has at most one).
    private static func split(_ qname: [UInt8]) -> (prefix: [UInt8], local: [UInt8]) {
        guard let colon = qname.firstIndex(of: UInt8(ascii: ":")) else { return ([], qname) }
        return (Array(qname[..<colon]), Array(qname[(colon + 1)...]))
    }

    // MARK: start tags

    private mutating func beginTag() {
        detail = nil
        let (prefix, local) = Self.split(name)
        if !nameTooLong, interestingNames.contains(local) {
            detail = Detail(
                prefix: prefix, localName: local, start: tagStart, end: nil, attributes: [], overflow: false)
        }
        whitespaceStart = nil
        state = .inTag
    }

    private mutating func inTag(_ byte: UInt8) {
        if Self.isSpace(byte) {
            if whitespaceStart == nil { whitespaceStart = position }
        } else if byte == UInt8(ascii: ">") {
            endStartTag(empty: false)
        } else if byte == UInt8(ascii: "/") {
            state = .slash
        } else if Self.endsName(byte) {
            failed = true
        } else {
            // an attribute must follow white space (XML 1.0 §3.1, production 40)
            guard let start = whitespaceStart else {
                failed = true
                return
            }
            resetName()
            if detail != nil { appendName(byte) }
            attribute = Attribute(prefix: [], localName: [], rawValue: [], start: start, end: 0)
            state = .attributeName
        }
    }

    private mutating func endAttributeName() {
        let (prefix, local) = Self.split(name)
        keepsAttribute =
            detail != nil && !nameTooLong && (capturesNodes || interestingAttributes.contains(local))
        attribute?.prefix = prefix
        attribute?.localName = local
        if keepsAttribute { attribute?.rawValue.reserveCapacity(32) }
    }

    private mutating func endAttribute() {
        if keepsAttribute, var finished = attribute {
            finished.end = position + 1
            if detail?.attributes.count ?? 0 < Self.attributeLimit {
                detail?.attributes.append(finished)
            } else {
                detail?.overflow = true
            }
        }
        attribute = nil
        keepsAttribute = false
        whitespaceStart = nil
    }

    private mutating func endStartTag(empty: Bool) {
        let tagOrdinal = ordinal
        ordinal += 1
        let interest = detail.flatMap { interestingNames.firstIndex(of: $0.localName) }
        if capturesNodes {
            events.append(
                Event(
                    kind: .start, ordinal: tagOrdinal, depth: depth, start: tagStart, contentStart: 0, contentEnd: 0,
                    decisive: detail != nil))
        } else {
            queue.append(Tag(ordinal: tagOrdinal, depth: depth, interest: interest))
        }
        if var found = detail {
            if empty { found.end = position + 1 }
            details[tagOrdinal] = found
            if !empty { openDetails.append((depth, tagOrdinal)) }
        }
        detail = nil
        rootSeen = true
        if !empty { depth += 1 }
        if empty, depth == 0 { rootClosed = true }
        enterText()
    }

    // MARK: end tags

    private mutating func endTag() {
        depth -= 1
        guard depth >= 0 else {
            failed = true
            return
        }
        if let open = openDetails.last, open.depth == depth {
            openDetails.removeLast()
            if var found = details[open.ordinal] {
                let (prefix, local) = Self.split(name)
                // libxml2 checks every end tag; this one is checked again because its offset is used
                guard !nameTooLong, prefix == found.prefix, local == found.localName else {
                    failed = true
                    return
                }
                found.end = position + 1
                details[open.ordinal] = found
            }
        }
        if depth == 0 { rootClosed = true }
        if capturesNodes {
            events.append(
                Event(
                    kind: .end, ordinal: 0, depth: depth, start: tagStart, contentStart: 0, contentEnd: 0,
                    decisive: false))
        }
        enterText()
    }

    // MARK: nodes (capture mode)

    private mutating func overflow() {
        overflowed = true
        failed = true
    }

    /// A "<" ends the text node `textStart..<position`.
    private mutating func finishText() {
        guard depth > 0, textHasContent, position > textStart else { return }
        events.append(
            Event(
                kind: .text, ordinal: 0, depth: depth, start: textStart, contentStart: textStart,
                contentEnd: position, decisive: true))
    }

    /// The ">" of "-->" or "]]>" is the current byte.
    private mutating func finishDelimited(_ kind: Event.Kind, opening: Int64) {
        let contentStart = tagStart + opening
        let contentEnd = position - 2
        if capturesNodes, contentEnd - contentStart > Int64(valueLimit) { overflow() }
        if capturesNodes, contentEnd > contentStart {
            events.append(
                Event(
                    kind: kind, ordinal: 0, depth: depth, start: contentStart, contentStart: contentStart,
                    contentEnd: contentEnd, decisive: true))
        }
        enterText()
    }
}
