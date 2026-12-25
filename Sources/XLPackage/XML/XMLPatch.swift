/// One change of the uncompressed bytes of a part: `range` of the source gives way to `replacement`
/// (design 3.2, section 2.2). No replacement is a cut, an empty range is an insertion.
package struct SplicePatch: Sendable, Hashable {
    /// What the range is. The bytes at its edges are checked while the part is copied, so an offset that went
    /// wrong gives a refusal and not a damaged part.
    package enum Kind: Sendable, Hashable {
        /// One or more whole elements (or tags): from "<" to ">".
        case element
        /// One or more attributes, each with the white space before it: from white space to a closing quote.
        case attribute
        /// An attribute value between its quotes; may be empty.
        case value
        /// Nothing: whole elements are put in right after a ">".
        case insertion
        /// The number of an external link in a formula: digits between "[" and "]", which stay (design 4.2, 5.1).
        case digits
        /// All that stands between two neighbouring tags, without markup of its own; may be empty. The replacement is
        /// escaped already (`XMLEscape.text`).
        case text
        /// The name in a start or an end tag, with its prefix.
        case name
    }

    package let kind: Kind
    package let range: Range<Int64>
    package let replacement: [UInt8]

    package init(_ kind: Kind, _ range: Range<Int64>, replacement: [UInt8] = []) {
        self.kind = kind
        self.range = range
        self.replacement = replacement
    }

    package var isCut: Bool { replacement.isEmpty && !range.isEmpty }

    /// The range and the replacement have the form `kind` promises.
    var isWellFormed: Bool {
        guard range.lowerBound >= 0 else { return false }
        switch kind {
        case .element: return !range.isEmpty && (replacement.isEmpty || Self.isMarkup(replacement))
        case .attribute:
            guard !range.isEmpty else { return false }
            guard let first = replacement.first, let last = replacement.last else { return true }
            return Self.isSpace(first) && Self.isQuote(last)
        case .value:
            // nothing that would need escaping, in either kind of quotes
            return !replacement.contains {
                $0 < 0x20 || $0 == UInt8(ascii: "<") || $0 == UInt8(ascii: "&") || Self.isQuote($0)
            }
        case .insertion: return range.isEmpty && Self.isMarkup(replacement)
        case .digits: return !range.isEmpty && !replacement.isEmpty && replacement.allSatisfy(Self.isDigit)
        case .text: return XMLEscape.isEscapedText(replacement)
        case .name: return !range.isEmpty && Self.isQualifiedName(replacement)
        }
    }

    /// One or two names with a ":" between them. Letters beyond ASCII are not looked at.
    private static func isQualifiedName(_ bytes: [UInt8]) -> Bool {
        let parts = bytes.split(separator: UInt8(ascii: ":"), omittingEmptySubsequences: false)
        return parts.count <= 2
            && parts.allSatisfy { part in
                guard let first = part.first, !isDigit(first), first != UInt8(ascii: "-"), first != UInt8(ascii: ".")
                else { return false }
                return part.allSatisfy(isNameByte)
            }
    }

    static func isNameByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"), 0x80...: true
        case UInt8(ascii: "_"), UInt8(ascii: "-"), UInt8(ascii: "."): true
        default: isDigit(byte)
        }
    }

    private static func isMarkup(_ bytes: [UInt8]) -> Bool {
        bytes.first == UInt8(ascii: "<") && bytes.last == UInt8(ascii: ">")
    }

    static func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    static func isDigit(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }

    static func isQuote(_ byte: UInt8) -> Bool {
        byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'")
    }
}

/// Plain text → the bytes of a UTF-8 part. nil: a character that XML 1.0 (2.2, Char) cannot hold, not even escaped.
package enum XMLEscape {
    package static func text(_ text: String) -> [UInt8]? { escaped(text, quote: nil) }

    /// Between quotes of this kind.
    package static func attribute(_ value: String, quote: UInt8 = UInt8(ascii: "\"")) -> [UInt8]? {
        escaped(value, quote: quote)
    }

    private static func escaped(_ text: String, quote: UInt8?) -> [UInt8]? {
        guard text.unicodeScalars.allSatisfy(isAllowed) else { return nil }
        var result: [UInt8] = []
        result.reserveCapacity(text.utf8.count)
        for byte in text.utf8 {
            switch byte {
            case UInt8(ascii: "<"): result += Array("&lt;".utf8)
            case UInt8(ascii: ">"): result += Array("&gt;".utf8)
            case UInt8(ascii: "&"): result += Array("&amp;".utf8)
            // a reader makes a line feed of it
            case 0x0D: result += Array("&#13;".utf8)
            // and a space of these, in a value
            case 0x09 where quote != nil: result += Array("&#9;".utf8)
            case 0x0A where quote != nil: result += Array("&#10;".utf8)
            case UInt8(ascii: "\"") where quote == byte: result += Array("&quot;".utf8)
            case UInt8(ascii: "'") where quote == byte: result += Array("&#39;".utf8)
            default: result.append(byte)
            }
        }
        return result
    }

    private static func isAllowed(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x09, 0x0A, 0x0D: true
        case 0..<0x20, 0xFFFE, 0xFFFF: false
        default: true
        }
    }

    /// What `text` makes: no markup, no raw control character, and every "&" begins a reference of its kind.
    static func isEscapedText(_ bytes: [UInt8]) -> Bool {
        var index = 0
        while index < bytes.count {
            switch bytes[index] {
            case UInt8(ascii: "<"), UInt8(ascii: ">"): return false
            case UInt8(ascii: "&"):
                let rest = bytes[index...]
                guard ["&lt;", "&gt;", "&amp;", "&#13;"].contains(where: { rest.starts(with: $0.utf8) }) else {
                    return false
                }
            case 0..<0x20: guard bytes[index] == 0x09 || bytes[index] == 0x0A else { return false }
            default: break
            }
            index += 1
        }
        return true
    }
}

package enum SplicePatchError: Error, Sendable, Equatable {
    /// Two changes of the same bytes, or two insertions at one place: their order would be a guess.
    case overlap
    /// The range or the replacement does not have the form of its kind.
    case malformed
    /// More patches than the list may hold.
    case tooMany
}

/// The patches of one part, sorted and disjoint. Cuts of the same kind that touch are one patch: 27 million
/// neighbouring cells of a real sheet are 133 patches.
package struct SplicePatchList: Sendable {
    /// ADR-0012, item 2.
    package static let defaultLimit = 4_000_000

    package private(set) var patches: [SplicePatch] = []
    private let limit: Int

    package init(limit: Int = Self.defaultLimit) {
        self.limit = limit
    }

    /// How many bytes longer the result is than the source (negative: shorter).
    package var sizeChange: Int64 {
        patches.reduce(0) { $0 + Int64($1.replacement.count) - ($1.range.upperBound - $1.range.lowerBound) }
    }

    /// Adds a patch in any order; document order is the fast one. An `.element` patch swallows the patches that
    /// lie inside it: a row is cut after its cells were. Any other contact of two patches is an overlap.
    /// On an error the list is as it was.
    package mutating func add(_ patch: SplicePatch) throws(SplicePatchError) {
        guard patch.isWellFormed else { throw .malformed }
        let lower = patch.range.lowerBound
        let upper = patch.range.upperBound
        // [first, last): the patches that share bytes with the new one or lie inside it
        var first = patches.count
        if let end = patches.last?.range.upperBound, end >= lower { first = firstIndex(endingAtOrAfter: lower) }
        while first < patches.count, Self.isBefore(patches[first], patch) { first += 1 }
        var last = first
        while last < patches.count, !Self.isBefore(patch, patches[last]) {
            let other = patches[last].range
            guard patch.kind == .element, other.lowerBound >= lower, other.upperBound <= upper else { throw .overlap }
            last += 1
        }
        var merged = patch
        var from = first
        var to = last
        if patch.isCut {
            if from > 0, let joined = Self.join(patches[from - 1], merged) {
                merged = joined
                from -= 1
            }
            if to < patches.count, let joined = Self.join(merged, patches[to]) {
                merged = joined
                to += 1
            }
        }
        guard patches.count - (to - from) < limit else { throw .tooMany }
        if from == patches.count {
            patches.append(merged)
        } else if to - from == 1 {
            patches[from] = merged
        } else {
            patches.replaceSubrange(from..<to, with: CollectionOfOne(merged))
        }
    }

    /// `a` ends before `b` starts. An insertion stands before a patch that starts at its place and after one that
    /// ends there; two insertions at one place, or an insertion and an empty value there, have no order.
    static func isBefore(_ a: SplicePatch, _ b: SplicePatch) -> Bool {
        guard a.range.upperBound <= b.range.lowerBound else { return false }
        return !(a.range.isEmpty && b.range.isEmpty && a.range.lowerBound == b.range.lowerBound)
    }

    private static func join(_ a: SplicePatch, _ b: SplicePatch) -> SplicePatch? {
        guard a.isCut, b.isCut, a.kind == b.kind, a.range.upperBound == b.range.lowerBound else { return nil }
        return SplicePatch(a.kind, a.range.lowerBound..<b.range.upperBound)
    }

    private func firstIndex(endingAtOrAfter offset: Int64) -> Int {
        var low = 0
        var high = patches.count
        while low < high {
            let middle = (low + high) / 2
            if patches[middle].range.upperBound < offset { low = middle + 1 } else { high = middle }
        }
        return low
    }
}

/// The bytes of `source` with `patches` applied: the second pass as a source, so that a deflater can pull from it.
/// Every byte outside the patches is handed on as it was read. The edges of each patch are checked on the way
/// (`SplicePatch.Kind`); a failed check, or a source that ends before the last patch, throws
/// `PartReadError.sizeMismatch` and sets `spliceFailure`.
package final class PatchedSource: ByteSource {
    private let source: any ByteSource
    private let patches: [SplicePatch]
    private var next = 0  // the first patch not yet finished
    private var step = Step.copying
    package private(set) var spliceFailure: SpliceError?

    private var buffer = [UInt8](repeating: 0, count: 64 << 10)
    private var filled = 0
    private var index = 0  // in `buffer`, the next byte to take
    private var position: Int64 = 0  // of that byte in the source
    private var previous: UInt8?  // the source byte before it
    private var finished = false

    private enum Step {
        case copying  // up to the next patch
        case dropping(until: UInt8?)  // inside its range; the byte that must follow it for a value, digits or a text
        case closing(UInt8)  // the next source byte must be this one
        case endingName  // the next source byte must not go on with the name
        case inserting(from: Int)  // bytes of the replacement already written
    }

    package convenience init(_ source: some ByteSource, patches: SplicePatchList) {
        self.init(source, sorted: patches.patches)
    }

    /// `sorted` must be as `SplicePatchList` keeps them; anything else is refused at the first read.
    package init(_ source: some ByteSource, sorted patches: [SplicePatch]) {
        self.source = source
        self.patches = patches
        let ordered = zip(patches, patches.dropFirst()).allSatisfy { SplicePatchList.isBefore($0, $1) }
        if !ordered || !patches.allSatisfy(\.isWellFormed) { spliceFailure = .overlap }
    }

    package func read(into output: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
        if spliceFailure != nil { throw .sizeMismatch }
        guard output.count > 0, !finished else { return 0 }
        var written = 0
        while written < output.count {
            if case .inserting(let from) = step {
                let replacement = patches[next].replacement
                let count = min(replacement.count - from, output.count - written)
                output[written...].copyBytes(from: replacement[from..<(from + count)])
                written += count
                if from + count == replacement.count { finishPatch() } else { step = .inserting(from: from + count) }
                continue
            }
            if case .copying = step, next < patches.count, patches[next].range.lowerBound == position {
                try enterPatch()
                continue
            }
            if index == filled {
                // what is written goes out first: an error of the source is thrown by a call that wrote nothing
                if written > 0 { break }
                guard try refill() else {
                    guard next == patches.count else { return try fail() }
                    finished = true
                    return 0
                }
            }
            switch step {
            case .copying:
                let stop = next < patches.count ? patches[next].range.lowerBound - position : Int64(filled - index)
                let count = min(Int(min(stop, Int64(filled - index))), output.count - written)
                output[written...].copyBytes(from: buffer[index..<(index + count)])
                written += count
                advance(count)
            case .dropping(let closing):
                let range = patches[next].range
                let count = Int(min(range.upperBound - position, Int64(filled - index)))
                if position == range.lowerBound, !Self.starts(patches[next].kind, buffer[index]) { return try fail() }
                let dropped = buffer[index..<(index + count)]
                if patches[next].kind == .digits {
                    guard dropped.allSatisfy(SplicePatch.isDigit) else { return try fail() }
                } else if patches[next].kind == .name {
                    guard dropped.allSatisfy({ SplicePatch.isNameByte($0) || $0 == UInt8(ascii: ":") }) else {
                        return try fail()
                    }
                } else if let closing, dropped.contains(closing) {
                    return try fail()
                }
                advance(count)
                if position == range.upperBound { try leaveRange(closing: closing) }
            case .closing(let closing):
                guard buffer[index] == closing else { return try fail() }
                step = .inserting(from: 0)
            case .endingName:
                let byte = buffer[index]
                guard SplicePatch.isSpace(byte) || byte == UInt8(ascii: "/") || byte == UInt8(ascii: ">") else {
                    return try fail()
                }
                step = .inserting(from: 0)
            case .inserting: break  // handled above
            }
        }
        return written
    }

    private func advance(_ count: Int) {
        guard count > 0 else { return }
        index += count
        position += Int64(count)
        previous = buffer[index - 1]
    }

    /// `position` is the start of the next patch.
    private func enterPatch() throws(PartReadError) {
        let patch = patches[next]
        switch patch.kind {
        case .element, .attribute: step = .dropping(until: nil)
        case .value:
            guard let quote = previous, SplicePatch.isQuote(quote) else {
                _ = try fail()
                return
            }
            step = patch.range.isEmpty ? .closing(quote) : .dropping(until: quote)
        case .insertion:
            guard previous == UInt8(ascii: ">") else {
                _ = try fail()
                return
            }
            step = .inserting(from: 0)
        case .digits:
            guard previous == UInt8(ascii: "[") else {
                _ = try fail()
                return
            }
            step = .dropping(until: UInt8(ascii: "]"))
        case .text:
            guard previous == UInt8(ascii: ">") else {
                _ = try fail()
                return
            }
            let tag = UInt8(ascii: "<")
            step = patch.range.isEmpty ? .closing(tag) : .dropping(until: tag)
        case .name:
            guard previous == UInt8(ascii: "<") || previous == UInt8(ascii: "/") else {
                _ = try fail()
                return
            }
            step = .dropping(until: nil)
        }
    }

    /// The whole range is dropped; `previous` is its last byte.
    private func leaveRange(closing: UInt8?) throws(PartReadError) {
        if let closing {
            step = .closing(closing)
            return
        }
        if patches[next].kind == .name {
            step = .endingName
            return
        }
        guard let last = previous,
            patches[next].kind == .element ? last == UInt8(ascii: ">") : SplicePatch.isQuote(last)
        else {
            _ = try fail()
            return
        }
        step = .inserting(from: 0)
        if patches[next].replacement.isEmpty { finishPatch() }
    }

    private func finishPatch() {
        next += 1
        step = .copying
    }

    private static func starts(_ kind: SplicePatch.Kind, _ byte: UInt8) -> Bool {
        switch kind {
        case .element: byte == UInt8(ascii: "<")
        case .attribute: SplicePatch.isSpace(byte)
        case .value, .insertion, .digits, .text, .name: true
        }
    }

    /// False at the end of the source.
    private func refill() throws(PartReadError) -> Bool {
        var outcome: Result<Int, PartReadError> = .success(0)
        buffer.withUnsafeMutableBytes { bytes in
            do throws(PartReadError) {
                outcome = .success(try source.read(into: bytes))
            } catch {
                outcome = .failure(error)
            }
        }
        filled = try outcome.get()
        index = 0
        return filled > 0
    }

    private func fail() throws(PartReadError) -> Int {
        if spliceFailure == nil { spliceFailure = .desync }
        throw .sizeMismatch
    }
}

@available(*, unavailable)
extension PatchedSource: Sendable {}

// MARK: - reading with byte offsets

/// A whole element, known at its end.
package struct XMLElementSpan: Sendable, Hashable {
    package let depth: Int  // root 0
    /// The "<" of the start tag.
    package let start: Int64
    /// After the ">" of the start tag, and the "<" of the end tag; both `end` for `<c/>`.
    package let contentStart: Int64
    package let contentEnd: Int64
    /// After the last ">".
    package let end: Int64

    package var range: Range<Int64> { start..<end }
    package var startTag: Range<Int64> { start..<contentStart }
    package var content: Range<Int64> { contentStart..<contentEnd }
}

/// Where one attribute of a start tag is.
package struct XMLAttributeSpan: Sendable, Hashable {
    /// The white space before the name, the name, "=" and the quoted value: what an `.attribute` cut removes.
    package let range: Range<Int64>
    /// Between the quotes: what a `.value` patch replaces.
    package let value: Range<Int64>
}

/// Gets the SAX2 events of a part together with the byte offsets of the tags. SAX2 says what an element is, the
/// offsets say where; both were already compared when a method is called.
package protocol XMLTagHandler: XMLTextRunHandler {
    /// `.skipChildren` keeps the events of the subtree from the handler; its tags are compared all the same.
    func start(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) -> XMLDirective
    func end(_ name: XMLNameID?, _ element: XMLElementSpan, _ window: XMLTagWindow) -> XMLDirective
    func text(_ value: String, of name: XMLNameID?, depth: Int) -> XMLDirective
}

extension XMLTagHandler {
    package func end(_ name: XMLNameID?, _ element: XMLElementSpan, _ window: XMLTagWindow) -> XMLDirective { .proceed }
    package func text(_ value: String, of name: XMLNameID?, depth: Int) -> XMLDirective { .proceed }
}

/// Reads a UTF-8 part once with libxml2 and `XMLTagLexer` side by side (design 3.2, section 2.3, item 1).
/// Number, depth and name of every start and end tag must agree, else `SpliceError.desync`.
/// Memory: two chunks, the open elements, and what the handler holds in the window.
package enum XMLTagWalk {
    /// `tracked`: the names the handler decides on; for these the lexer must have seen the same local name.
    /// `detailed`: those whose attributes `XMLTagWindow.attribute` may look up. Names outside `vocabulary` are ignored.
    /// `windowLimit`: how many bytes the window may keep; more is `read(.limitExceeded(.text))`.
    ///
    /// A handler that returns `.stop` ends the walk early (`stoppedEarly`); only then is the rest not checked.
    package static func run<Handler: XMLTagHandler>(
        _ handler: Handler, over source: some ByteSource, vocabulary: XMLVocabulary, tracked: [XMLName] = [],
        detailed: [XMLName] = [], limits: ReadLimits, windowLimit: Int = 64 << 20
    ) throws(SpliceError) -> XMLParseSummary {
        try run(
            handler, over: source, vocabulary: vocabulary, tracked: tracked, detailed: detailed, limits: limits,
            windowLimit: windowLimit, tamper: nil)
    }

    /// `tamper` lets tests break the lexer after each chunk.
    static func run<Handler: XMLTagHandler>(
        _ handler: Handler, over source: some ByteSource, vocabulary: XMLVocabulary, tracked: [XMLName],
        detailed: [XMLName], limits: ReadLimits, windowLimit: Int, tamper: ((inout [XMLTagSpan]) -> Void)?
    ) throws(SpliceError) -> XMLParseSummary {
        let window = XMLTagWindow(
            source, vocabulary: vocabulary, tracked: tracked, detailed: detailed, limits: limits,
            windowLimit: windowLimit)
        window.tamper = tamper
        let session = WalkSession(handler, window: window)
        let summary: XMLParseSummary
        do {
            summary = try XMLReader(vocabulary: vocabulary, limits: limits).parse(session, handler: session)
        } catch {
            // the reason the part cannot be read comes before a disagreement it caused, as in `XMLSplice`
            if window.failure == .unsupportedEncoding { throw .unsupportedEncoding }
            throw .read(error)
        }
        if summary.cancelled { throw .cancelled }
        // a part in another encoding also disagrees with the lexer: name the cause, not the symptom
        if window.feed.declaresForeignEncoding { throw .unsupportedEncoding }
        if let failure = window.failure { throw failure }
        if !summary.stoppedEarly, !window.isFinished { throw .desync }
        return summary
    }
}

/// The lexer's side of a walk: attributes of the current start tag, and the bytes of recent tags.
/// Valid only inside the calls of the handler. Any request it cannot answer exactly fails the whole walk.
package final class XMLTagWindow {
    fileprivate var feed: XMLLexerFeed
    fileprivate private(set) var failure: SpliceError?
    fileprivate var tamper: ((inout [XMLTagSpan]) -> Void)?

    private let names: [XMLName]
    /// By `XMLNameID`: the index of the name in the lexer's list, nil for a name that is not tracked.
    private let lexerNames: [Int?]
    private var started = 0

    /// Source bytes from `base` on.
    private var bytes: [UInt8] = []
    private var base: Int64 = 0
    private var held: Int64?
    private let limit: Int

    private struct Open {
        let nameIndex: Int?
        let start: Int64
        let contentStart: Int64
        let isEmpty: Bool
    }
    private var open: [Open] = []

    fileprivate init(
        _ source: some ByteSource, vocabulary: XMLVocabulary, tracked: [XMLName], detailed: [XMLName],
        limits: ReadLimits, windowLimit: Int
    ) {
        names = vocabulary.names
        limit = windowLimit
        func locals(_ names: [XMLName]) -> [[UInt8]] {
            var result: [[UInt8]] = []
            for name in names {
                let local = Array(name.localName.utf8)
                if !result.contains(local) { result.append(local) }
            }
            return result
        }
        let lexer = XMLTagLexer(
            spansOf: locals(detailed), tracked: locals(tracked), valueLimit: max(limits.maxTextAccumulationBytes, 1))
        let wanted = Set(tracked + detailed)
        lexerNames = vocabulary.names.map { name in
            wanted.contains(name) ? lexer.interestingNames.firstIndex(of: Array(name.localName.utf8)) : nil
        }
        feed = XMLLexerFeed(source, lexer: lexer)
    }

    // MARK: for the handler

    /// Where the attribute `name` of the element just started is; nil if it has none. The tag must be `detailed`.
    /// The bytes are found by local name and value, as SAX2 gave them. Prefixes are not resolved: two prefixed
    /// attributes with the same local name and value cannot be told apart and fail the walk.
    package func attribute(
        _ name: XMLNameID, of element: borrowing XMLStartElement, _ tag: XMLTagSpan
    ) -> XMLAttributeSpan? {
        guard let value = element.attribute(name) else { return nil }
        let index = Int(name.rawValue)
        guard tag.isComplete, names.indices.contains(index) else { return refuse() }
        let wanted = names[index]
        let decoded = Array(value.utf8)
        var found: XMLAttributeSpan?
        for attribute in feed.lexer.attributes(of: tag) {
            let qname = feed.lexer.name(of: attribute)
            let colon = qname.firstIndex(of: UInt8(ascii: ":"))
            let local = colon.map { qname[($0 + 1)...] } ?? qname
            guard local.elementsEqual(wanted.localName.utf8) else { continue }
            if wanted.namespace == nil {
                guard colon == nil else { continue }
            } else {
                guard let colon, !qname[..<colon].elementsEqual("xmlns".utf8) else { continue }
            }
            guard XMLAttributeValue.decode(Array(feed.lexer.rawValue(of: attribute))) == decoded else { continue }
            guard found == nil else { return refuse() }
            found = XMLAttributeSpan(
                range: attribute.start..<attribute.end,
                value: attribute.valueStart..<(attribute.valueStart + Int64(attribute.valueLength)))
        }
        return found ?? refuse()
    }

    /// Keeps the bytes from `offset` on until `release`, to read them with `withBytes` at the end of an element.
    /// `offset` is the start of the current tag (or later); a new call replaces the old one.
    package func hold(from offset: Int64) {
        guard offset >= base else {
            fail(.desync)
            return
        }
        held = offset
    }

    package func release() {
        held = nil
    }

    /// The source bytes of `range`: of the current tag, or of anything since `hold`. nil, and the walk fails, if
    /// they are not in the window.
    package func withBytes<Result>(
        _ range: Range<Int64>, _ body: (UnsafeBufferPointer<UInt8>) -> Result
    ) -> Result? {
        guard range.lowerBound >= base, range.upperBound <= base + Int64(bytes.count) else {
            fail(.desync)
            return nil
        }
        let first = Int(range.lowerBound - base)
        let last = Int(range.upperBound - base)
        return bytes.withUnsafeBufferPointer { body(UnsafeBufferPointer(rebasing: $0[first..<last])) }
    }

    package func bytes(_ range: Range<Int64>) -> [UInt8]? {
        withBytes(range) { Array($0) }
    }

    // MARK: for the session

    fileprivate func read(into buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
        if failure != nil { throw .xml(line: 0, column: 0, offset: 0) }
        // SAX2 has seen all it can of the earlier chunks: what is behind the oldest tag still waiting can go
        let keep = min(held ?? .max, feed.lexer.spanHoldOffset)
        let gone = Int(min(max(keep - base, 0), Int64(bytes.count)))
        if gone == bytes.count { bytes.removeAll(keepingCapacity: true) } else { bytes.removeFirst(gone) }
        base += Int64(gone)
        let count: Int
        do {
            count = try feed.read(into: buffer)
        } catch {
            if feed.isForeign { fail(.unsupportedEncoding) }
            throw error
        }
        guard count > 0 else { return 0 }
        if let tamper { feed.lexer.tamperSpans(tamper) }
        guard bytes.isEmpty || bytes.count + count <= limit else {
            fail(.read(.limitExceeded(.text)))
            throw .limitExceeded(.text)
        }
        bytes.append(contentsOf: UnsafeRawBufferPointer(rebasing: buffer[..<count]))
        return count
    }

    /// The lexer's tag for the SAX2 start element; nil: they disagree.
    fileprivate func start(name: XMLNameID?, depth: Int) -> XMLTagSpan? {
        guard failure == nil, let tag = feed.lexer.nextSpan(), tag.kind != .end, tag.ordinal == started,
            tag.depth == depth, agrees(name, tag.nameIndex)
        else { return refuse() }
        started += 1
        open.append(
            Open(nameIndex: tag.nameIndex, start: tag.start, contentStart: tag.end, isEmpty: tag.kind == .empty))
        return tag
    }

    fileprivate func end(name: XMLNameID?, depth: Int) -> XMLElementSpan? {
        guard failure == nil, let element = open.popLast(), open.count == depth, agrees(name, element.nameIndex) else {
            return refuse()
        }
        var contentEnd = element.contentStart
        var end = element.contentStart
        if !element.isEmpty {
            guard let tag = feed.lexer.nextSpan(), tag.kind == .end, tag.depth == depth,
                tag.nameIndex == element.nameIndex
            else { return refuse() }
            contentEnd = tag.start
            end = tag.end
        }
        return XMLElementSpan(
            depth: depth, start: element.start, contentStart: element.contentStart, contentEnd: contentEnd, end: end)
    }

    /// A tracked name is always one the lexer recognised; the same local name in another namespace is not tracked.
    private func agrees(_ name: XMLNameID?, _ lexerName: Int?) -> Bool {
        guard let name, let wanted = lexerNames[Int(name.rawValue)] else { return true }
        return wanted == lexerName
    }

    fileprivate var isFinished: Bool {
        feed.agrees(startTags: started) && open.isEmpty && feed.lexer.nextSpan() == nil
    }

    fileprivate func fail(_ error: SpliceError) {
        if failure == nil { failure = error }
    }

    private func refuse<Value>() -> Value? {
        fail(.desync)
        return nil
    }
}

@available(*, unavailable)
extension XMLTagWindow: Sendable {}

/// Joins the two sides: libxml2 pulls the bytes through the window, and its events meet the lexer's tags here.
private final class WalkSession<Handler: XMLTagHandler>: ByteSource, XMLEventHandler {
    private let handler: Handler
    private let window: XMLTagWindow
    private var skipDepth: Int?

    init(_ handler: Handler, window: XMLTagWindow) {
        self.handler = handler
        self.window = window
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
        try window.read(into: buffer)
    }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        guard let tag = window.start(name: element.name, depth: element.depth) else { return .stop }
        guard skipDepth == nil else { return .proceed }
        let directive = handler.start(element, tag, window)
        guard window.failure == nil else { return .stop }
        if directive == .skipChildren {
            skipDepth = element.depth
            return .proceed
        }
        return directive
    }

    func end(_ name: XMLNameID?, depth: Int) -> XMLDirective {
        guard let element = window.end(name: name, depth: depth) else { return .stop }
        if let skipped = skipDepth {
            guard depth == skipped else { return .proceed }
            skipDepth = nil
        }
        let directive = handler.end(name, element, window)
        return window.failure == nil ? directive : .stop
    }

    func text(_ value: String, of name: XMLNameID?, depth: Int) -> XMLDirective {
        handler.text(value, of: name, depth: depth)
    }

    /// The reader does not know what is skipped here: `start` answers `.proceed` for it.
    var wantsTextRuns: Bool { skipDepth == nil && handler.wantsTextRuns }

    func textRun(_ value: String, depth: Int) -> XMLDirective {
        handler.textRun(value, depth: depth)
    }

    var takesTextPieces: Bool { handler.takesTextPieces }

    func textPiece(_ bytes: UnsafeBufferPointer<UInt8>) {
        if skipDepth == nil { handler.textPiece(bytes) }
    }
}
