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
///
/// Span mode (`init(spansOf:…)`, design 3.2, section 2.1) is for sheets with millions of cells: every start and end
/// tag gives one plain record, and the attributes of detailed tags go to one shared buffer, so no tag allocates.
/// A tag that lies whole inside a chunk and has the usual form is read by `quickTag`; anything else goes through
/// the same automaton, byte by byte, and gives the same records.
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

    /// Span mode: one attribute of a detailed tag. Its bytes are in `spanBytes`: the name, then the raw value.
    struct SpanAttribute: Equatable {
        var start: Int64  // the white space before the name
        var valueStart: Int64  // after the opening quote
        var bytes: Int  // position in the stream of `spanBytes`
        var nameLength: Int
        var valueLength: Int
        var end: Int64 { valueStart + Int64(valueLength) + 1 }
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
    /// Span mode: `interestingNames` are the tracked names, the first `detailedCount` of them keep attributes.
    private let recordsSpans: Bool
    private let detailedCount: Int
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

    // span mode; the attributes and bytes of taken spans are dropped, `…Base` counts them
    private var spans: [XMLTagSpan] = []
    private var spanHead = 0
    private var spanAttributes: [SpanAttribute] = []
    private var spanAttributeBase = 0
    private var spanBytes: [UInt8] = []
    private var spanByteBase = 0
    // the tag being read
    private var spanName: Int?
    private var spanIsDetailed = false
    private var spanOverflow = false
    private var spanFirstAttribute = 0
    private var openAttribute: SpanAttribute?

    init(
        interestingNames: [[UInt8]], interestingAttributes: [[UInt8]], valueLimit: Int, capturesNodes: Bool = false
    ) {
        self.interestingNames = interestingNames
        self.interestingAttributes = interestingAttributes
        self.valueLimit = valueLimit
        self.capturesNodes = capturesNodes
        recordsSpans = false
        detailedCount = 0
    }

    /// Span mode. `detailed`: local names whose tags keep their attributes; `tracked`: names only recognised.
    init(spansOf detailed: [[UInt8]], tracked: [[UInt8]], valueLimit: Int) {
        interestingNames = detailed + tracked.filter { !detailed.contains($0) }
        interestingAttributes = []
        self.valueLimit = valueLimit
        capturesNodes = false
        recordsSpans = true
        detailedCount = detailed.count
    }

    // MARK: spans (span mode)

    /// The next start or end tag in document order, nil if the lexer has not seen its end yet.
    mutating func nextSpan() -> XMLTagSpan? {
        guard spanHead < spans.count else { return nil }
        let span = spans[spanHead]
        spanHead += 1
        return span
    }

    /// The first byte of the oldest tag not taken yet, or of the tag being read: a caller that copies bytes of
    /// tags keeps the input from here on.
    var spanHoldOffset: Int64 {
        if spanHead < spans.count { return spans[spanHead].start }
        switch state {
        case .text, .comment, .cdata, .instruction: return position
        default: return tagStart
        }
    }

    /// The attributes of a detailed span; valid until the next `feed`.
    func attributes(of span: XMLTagSpan) -> ArraySlice<SpanAttribute> {
        let first = span.firstAttribute - spanAttributeBase
        guard first >= 0, first + span.attributeCount <= spanAttributes.count else { return [] }
        return spanAttributes[first..<(first + span.attributeCount)]
    }

    func name(of attribute: SpanAttribute) -> ArraySlice<UInt8> {
        let first = attribute.bytes - spanByteBase
        guard first >= 0, first + attribute.nameLength <= spanBytes.count else { return [] }
        return spanBytes[first..<(first + attribute.nameLength)]
    }

    func rawValue(of attribute: SpanAttribute) -> ArraySlice<UInt8> {
        let first = attribute.bytes - spanByteBase + attribute.nameLength
        guard first >= 0, first + attribute.valueLength <= spanBytes.count else { return [] }
        return spanBytes[first..<(first + attribute.valueLength)]
    }

    /// Lets a test break the lexer on purpose: SAX2 must notice.
    mutating func tamperSpans(_ body: (inout [XMLTagSpan]) -> Void) {
        spans.removeFirst(spanHead)
        spanHead = 0
        body(&spans)
    }

    /// Drops the taken spans. SAX2 has taken nearly all of the previous chunk, so what moves is short.
    private mutating func compactSpans() {
        guard spanHead > 0 else { return }
        if spanHead == spans.count {
            spans.removeAll(keepingCapacity: true)
        } else {
            spans.removeFirst(spanHead)
        }
        spanHead = 0
        // the attributes of the tag being read are after those of every finished one
        let inTag = if case .text = state { false } else { true }
        let keep = spans.first?.firstAttribute ?? (inTag && spanIsDetailed ? spanFirstAttribute : nil)
        let attributes = keep.map { $0 - spanAttributeBase } ?? spanAttributes.count
        guard attributes > 0 else { return }
        // bytes of an attribute that is still being read are not in `spanAttributes` yet
        let bytes =
            attributes < spanAttributes.count
            ? spanAttributes[attributes].bytes - spanByteBase
            : (openAttribute.map { $0.bytes - spanByteBase } ?? spanBytes.count)
        spanAttributes.removeFirst(attributes)
        spanAttributeBase += attributes
        spanBytes.removeFirst(bytes)
        spanByteBase += bytes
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
        if recordsSpans { compactSpans() }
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
            if recordsSpans, case .text = state {
                let length = quickTag(bytes, at: index)
                if length > 0 {
                    index += length
                    continue
                }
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
            } else if detail != nil || spanIsDetailed {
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
                openAttribute?.valueStart = position + 1
            } else if !Self.isSpace(byte) {
                failed = true
            }
        case .value(let quote):
            if byte == quote {
                endAttribute()
                state = .inTag
            } else if byte == UInt8(ascii: "<") {
                failed = true
            } else if keepsAttribute, recordsSpans {
                if openAttribute?.valueLength ?? 0 < valueLimit {
                    spanBytes.append(byte)
                    openAttribute?.valueLength += 1
                } else {
                    spanOverflow = true
                    keepsAttribute = false
                    dropOpenAttributeBytes()
                }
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
        if recordsSpans {
            beginSpan()
            whitespaceStart = nil
            state = .inTag
            return
        }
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
            if detail != nil || spanIsDetailed { appendName(byte) }
            if recordsSpans {
                if spanIsDetailed {
                    openAttribute = SpanAttribute(
                        start: start, valueStart: 0, bytes: spanByteBase + spanBytes.count, nameLength: 0,
                        valueLength: 0)
                }
            } else {
                attribute = Attribute(prefix: [], localName: [], rawValue: [], start: start, end: 0)
            }
            state = .attributeName
        }
    }

    private mutating func endAttributeName() {
        if recordsSpans {
            keepsAttribute = spanIsDetailed && !nameTooLong
            if keepsAttribute {
                openAttribute?.nameLength = name.count
                spanBytes.append(contentsOf: name)
            } else if spanIsDetailed {
                spanOverflow = true
            }
            return
        }
        let (prefix, local) = Self.split(name)
        keepsAttribute =
            detail != nil && !nameTooLong && (capturesNodes || interestingAttributes.contains(local))
        attribute?.prefix = prefix
        attribute?.localName = local
        if keepsAttribute { attribute?.rawValue.reserveCapacity(32) }
    }

    private mutating func endAttribute() {
        if recordsSpans {
            if keepsAttribute, let finished = openAttribute {
                if spanAttributeBase + spanAttributes.count - spanFirstAttribute < Self.attributeLimit {
                    spanAttributes.append(finished)
                } else {
                    spanOverflow = true
                    dropOpenAttributeBytes()
                }
            }
            openAttribute = nil
            keepsAttribute = false
            whitespaceStart = nil
            return
        }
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
        if recordsSpans {
            finishSpan(empty: empty, end: position + 1)
            enterText()
            return
        }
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
        if recordsSpans {
            finishEndSpan(name: nameTooLong ? nil : name.withUnsafeBytes { trackedName($0) }, end: position + 1)
            enterText()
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

    // MARK: tags of span mode

    /// Index in `interestingNames` of the local part of a raw name, without a copy of it.
    private func trackedName(_ qname: UnsafeRawBufferPointer) -> Int? {
        var first = 0
        while first < qname.count, qname[first] != UInt8(ascii: ":") { first += 1 }
        first = first == qname.count ? 0 : first + 1
        let length = qname.count - first
        for index in interestingNames.indices where interestingNames[index].count == length {
            var offset = 0
            while offset < length, interestingNames[index][offset] == qname[first + offset] { offset += 1 }
            if offset == length { return index }
        }
        return nil
    }

    private mutating func beginSpan() {
        spanName = nameTooLong ? nil : name.withUnsafeBytes { trackedName($0) }
        spanIsDetailed = spanName.map { $0 < detailedCount } ?? false
        spanOverflow = false
        spanFirstAttribute = spanAttributeBase + spanAttributes.count
        openAttribute = nil
    }

    /// The bytes of an attribute that will not be recorded: nothing would ever free them.
    private mutating func dropOpenAttributeBytes() {
        guard let first = openAttribute.map({ $0.bytes - spanByteBase }), first <= spanBytes.count else { return }
        spanBytes.removeLast(spanBytes.count - first)
    }

    /// Records the start tag from `tagStart` to `end`.
    private mutating func finishSpan(empty: Bool, end: Int64) {
        spans.append(
            XMLTagSpan(
                kind: empty ? .empty : .start, isComplete: spanIsDetailed && !spanOverflow, depth: depth,
                ordinal: ordinal, nameIndex: spanName, start: tagStart, end: end, firstAttribute: spanFirstAttribute,
                attributeCount: spanAttributeBase + spanAttributes.count - spanFirstAttribute))
        ordinal += 1
        rootSeen = true
        spanIsDetailed = false
        if !empty { depth += 1 }
        if empty, depth == 0 { rootClosed = true }
    }

    /// Records the end tag from `tagStart` to `end`; `depth` is already that of its element.
    private mutating func finishEndSpan(name: Int?, end: Int64) {
        spans.append(
            XMLTagSpan(
                kind: .end, isComplete: false, depth: depth, ordinal: -1, nameIndex: name, start: tagStart, end: end,
                firstAttribute: spanAttributeBase + spanAttributes.count, attributeCount: 0))
        if depth == 0 { rootClosed = true }
    }

    /// Reads the whole start or end tag at the "<" at `index`. 0: it does not end in this chunk, or is not a plain
    /// tag, or something in it is unusual. Then nothing has changed, and the automaton reads it instead.
    private mutating func quickTag(_ bytes: UnsafeRawBufferPointer, at index: Int) -> Int {
        let count = bytes.count
        let base = position - Int64(index)  // offset of the chunk's first byte
        var next = index + 1
        guard next < count else { return 0 }
        if bytes[next] == UInt8(ascii: "/") {
            next += 1
            let nameStart = next
            while next < count, !Self.endsName(bytes[next]) { next += 1 }
            guard next < count, bytes[next] == UInt8(ascii: ">"), next - nameStart <= Self.nameLimit, depth > 0 else {
                return 0
            }
            tagStart = position
            depth -= 1
            finishEndSpan(
                name: trackedName(UnsafeRawBufferPointer(rebasing: bytes[nameStart..<next])),
                end: base + Int64(next) + 1)
            position = base + Int64(next) + 1
            return next + 1 - index
        }
        guard !rootClosed, !Self.endsName(bytes[next]), bytes[next] != UInt8(ascii: "!"),
            bytes[next] != UInt8(ascii: "?")
        else { return 0 }
        let nameStart = next
        while next < count, !Self.endsName(bytes[next]) { next += 1 }
        guard next < count, next - nameStart <= Self.nameLimit else { return 0 }
        let tracked = trackedName(UnsafeRawBufferPointer(rebasing: bytes[nameStart..<next]))
        let detailed = tracked.map { $0 < detailedCount } ?? false
        let attributesBefore = spanAttributes.count
        let bytesBefore = spanBytes.count
        var empty = false
        scan: while true {
            let spaceStart = next
            while next < count, Self.isSpace(bytes[next]) { next += 1 }
            guard next < count else { break scan }
            if bytes[next] == UInt8(ascii: ">") || bytes[next] == UInt8(ascii: "/") {
                if bytes[next] == UInt8(ascii: "/") {
                    next += 1
                    guard next < count, bytes[next] == UInt8(ascii: ">") else { break scan }
                    empty = true
                }
                tagStart = position
                spanName = tracked
                spanIsDetailed = detailed
                spanOverflow = false
                spanFirstAttribute = spanAttributeBase + attributesBefore
                finishSpan(empty: empty, end: base + Int64(next) + 1)
                position = base + Int64(next) + 1
                return next + 1 - index
            }
            let attributeStart = next
            guard spaceStart < next else { break scan }
            while next < count, !Self.endsName(bytes[next]) { next += 1 }
            let attributeEnd = next
            guard attributeEnd > attributeStart else { break scan }
            while next < count, Self.isSpace(bytes[next]) { next += 1 }
            guard next < count, bytes[next] == UInt8(ascii: "=") else { break scan }
            next += 1
            while next < count, Self.isSpace(bytes[next]) { next += 1 }
            guard next < count, bytes[next] == UInt8(ascii: "\"") || bytes[next] == UInt8(ascii: "'") else {
                break scan
            }
            let quote = bytes[next]
            next += 1
            let valueStart = next
            while next < count, bytes[next] != quote, bytes[next] != UInt8(ascii: "<") { next += 1 }
            guard next < count, bytes[next] == quote else { break scan }
            if detailed {
                guard attributeEnd - attributeStart <= Self.nameLimit, next - valueStart <= valueLimit,
                    spanAttributes.count - attributesBefore < Self.attributeLimit
                else { break scan }
                spanAttributes.append(
                    SpanAttribute(
                        start: base + Int64(spaceStart), valueStart: base + Int64(valueStart),
                        bytes: spanByteBase + spanBytes.count, nameLength: attributeEnd - attributeStart,
                        valueLength: next - valueStart))
                spanBytes.append(contentsOf: UnsafeRawBufferPointer(rebasing: bytes[attributeStart..<attributeEnd]))
                spanBytes.append(contentsOf: UnsafeRawBufferPointer(rebasing: bytes[valueStart..<next]))
            }
            next += 1
        }
        spanAttributes.removeLast(spanAttributes.count - attributesBefore)
        spanBytes.removeLast(spanBytes.count - bytesBefore)
        return 0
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

/// One start or end tag of a part: where its bytes are. A plain value: nothing is allocated for it.
package struct XMLTagSpan: Sendable, Hashable {
    package enum Kind: Sendable, Hashable { case start, empty, end }

    package let kind: Kind
    /// The attributes of the tag were all kept (`XMLTagWindow.attribute`).
    let isComplete: Bool
    /// Of the element, root 0.
    package let depth: Int
    /// The number among all start tags, from 0; −1 for an end tag.
    package let ordinal: Int
    /// Index in the lexer's list of names, nil for any other local name.
    let nameIndex: Int?
    /// The "<".
    package let start: Int64
    /// After the ">".
    package let end: Int64
    let firstAttribute: Int
    let attributeCount: Int

    package var range: Range<Int64> { start..<end }
}
