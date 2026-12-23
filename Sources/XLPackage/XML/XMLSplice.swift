/// A cut out of the uncompressed bytes of a part: a whole element or one attribute (design 2.2, section 2.4).
package struct SpliceRange: Sendable, Hashable, Comparable {
    package enum Kind: Sendable, Hashable { case element, attribute }

    package let offset: Int64
    package let length: Int64
    /// What the cut must look like: checked again while the part is copied.
    package let kind: Kind

    package init(offset: Int64, length: Int64, kind: Kind) {
        self.offset = offset
        self.length = length
        self.kind = kind
    }

    package var end: Int64 { offset + length }

    package static func < (lhs: SpliceRange, rhs: SpliceRange) -> Bool {
        (lhs.offset, lhs.length) < (rhs.offset, rhs.length)
    }
}

/// Which elements an edit removes from, in the words of the format layer. Core's `ElementSelector`
/// (ADR-0010) maps onto it one to one; the format layer cannot see Core's types (ADR-0004).
package enum SpliceSelector: Sendable, Hashable {
    /// `<Relationship Id=…>` of a `.rels` part (OPC namespace); the id compares byte for byte.
    case relationship(id: String)
    /// `<Override PartName=…>` of `[Content_Types].xml`; ASCII letters compare without case (OPC).
    case contentTypeOverride(part: PartName)
    /// SpreadsheetML `<pageSetup r:id=…>` (Transitional or Strict) whose relationship id is one of `relationshipIds`.
    case pageSetup(relationshipIds: [String])
}

package enum SpliceRemoval: Sendable, Hashable {
    /// From the "<" of the start tag to the ">" of the end tag or of "/>"; white space around stays.
    case element
    /// The white space before the name, the name, "=" with its white space, the quoted value.
    case attribute(XMLName)
}

package struct SpliceEdit: Sendable, Hashable {
    package let selector: SpliceSelector
    package let removal: SpliceRemoval
    /// Exact: any other number of matches refuses the edit (fail closed).
    package let expectedMatches: Int

    package init(selector: SpliceSelector, removal: SpliceRemoval, expectedMatches: Int) {
        self.selector = selector
        self.removal = removal
        self.expectedMatches = expectedMatches
    }
}

package enum SpliceError: Error, Sendable, Equatable {
    /// The part cannot be read or is not well-formed XML (libxml2, the source, a limit).
    case read(PartReadError)
    /// Not UTF-8: only UTF-8 parts are edited (design 2.2, section 2.2, item 4).
    case unsupportedEncoding
    /// The lexer and SAX2 disagree, or a cut does not look like what it should while copying.
    case desync
    /// Edit number `edit` matched `found` elements instead of `expected`.
    case matchCount(edit: Int, expected: Int, found: Int)
    /// Two cuts overlap, or an edit would remove the root element.
    case overlap
    case cancelled
}

/// Removes elements and attributes from an XML part as byte cuts: every other byte of the part stays as it was
/// (declaration, namespaces, unknown attributes and elements, quotes, white space, line ends).
///
/// Two passes. `locate` streams the part through libxml2 (`XMLReader`, ADR-0003) and `XMLTagLexer` at once:
/// SAX2 decides which elements match, with namespaces resolved; the lexer says where they are. Each start tag
/// is compared with the SAX2 event of the same number; any disagreement is `desync` and nothing is cut.
/// `apply` copies the part without the cuts.
package enum XMLSplice {
    /// Pass 1: the cuts of `edits`, sorted and disjoint.
    package static func locate(
        _ edits: [SpliceEdit], in source: some ByteSource, limits: ReadLimits
    ) throws(SpliceError) -> [SpliceRange] {
        try locate(edits, in: source, limits: limits, tamper: nil)
    }

    /// `tamper` lets tests break the lexer after each chunk.
    static func locate(
        _ edits: [SpliceEdit], in source: some ByteSource, limits: ReadLimits,
        tamper: ((inout [XMLTagLexer.Tag], inout [Int: XMLTagLexer.Detail]) -> Void)?
    ) throws(SpliceError) -> [SpliceRange] {
        guard !edits.isEmpty else { return [] }
        guard edits.allSatisfy({ $0.expectedMatches >= 0 }) else { throw .overlap }
        let session = SpliceSession(edits: edits, source: source, limits: limits)
        session.tamper = tamper
        let summary: XMLParseSummary
        do {
            summary = try XMLReader(vocabulary: session.vocabulary, limits: limits).parse(session, handler: session)
        } catch {
            if let failure = session.failure, failure == .unsupportedEncoding { throw failure }
            throw .read(error)
        }
        if summary.cancelled { throw .cancelled }
        // a part in another encoding also disagrees with the lexer: name the cause, not the symptom
        if session.declaresForeignEncoding { throw .unsupportedEncoding }
        if let failure = session.failure { throw failure }
        return try session.finish()
    }

    /// Pass 2: the part without `ranges`, through `write` in chunks. `ranges` come from `locate` on the same bytes.
    package static func apply<Failure: Error>(
        _ ranges: [SpliceRange], from source: some ByteSource, chunkBytes: Int = 64 << 10,
        to write: (UnsafeRawBufferPointer) throws(Failure) -> Void
    ) throws(SpliceApplyError<Failure>) {
        let spliced = SplicedSource(source, ranges: ranges)
        var buffer = [UInt8](repeating: 0, count: max(chunkBytes, 1))
        while true {
            var outcome: Result<Int, PartReadError> = .success(0)
            buffer.withUnsafeMutableBytes { bytes in
                do throws(PartReadError) {
                    outcome = .success(try spliced.read(into: bytes))
                } catch {
                    outcome = .failure(error)
                }
            }
            let count: Int
            switch outcome {
            case .success(let value): count = value
            case .failure(let error): throw .splice(spliced.spliceFailure ?? .read(error))
            }
            if count == 0 { return }
            var sinkFailure: Failure?
            buffer.withUnsafeBytes { bytes in
                do throws(Failure) {
                    try write(UnsafeRawBufferPointer(rebasing: bytes[..<count]))
                } catch {
                    sinkFailure = error
                }
            }
            if let sinkFailure { throw .sink(sinkFailure) }
        }
    }
}

package enum SpliceApplyError<Failure: Error>: Error {
    case splice(SpliceError)
    case sink(Failure)
}

/// The bytes of `source` without `ranges`: pass 2 as a source, so that a deflater can pull from it.
/// Each cut is checked on the way: an element cut starts with "<" and ends with ">", an attribute cut starts
/// with white space and ends with a quote. A failed check, or a source that ends before the last cut, throws
/// `PartReadError.sizeMismatch` and sets `spliceFailure` to `.desync`.
package final class SplicedSource: ByteSource {
    private let source: any ByteSource
    private let ranges: [SpliceRange]
    private var next = 0  // the first range not yet passed
    private var position: Int64 = 0  // of the source
    private var buffer: [UInt8] = []
    private var finished = false
    package private(set) var spliceFailure: SpliceError?

    package init(_ source: some ByteSource, ranges: [SpliceRange]) {
        self.source = source
        self.ranges = ranges.sorted()
        // cuts from `locate` are never empty and never overlap; anything else is not theirs
        let disjoint = zip(self.ranges, self.ranges.dropFirst()).allSatisfy { $0.end <= $1.offset }
        if !disjoint || self.ranges.contains(where: { $0.offset < 0 || $0.length <= 0 }) { spliceFailure = .overlap }
    }

    package func read(into output: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
        guard output.count > 0, !finished else { return 0 }
        if spliceFailure != nil { throw .sizeMismatch }
        if buffer.count < output.count { buffer = [UInt8](repeating: 0, count: output.count) }
        var written = 0
        while written == 0 {
            let want = output.count
            var outcome: Result<Int, PartReadError> = .success(0)
            buffer.withUnsafeMutableBytes { bytes in
                do throws(PartReadError) {
                    outcome = .success(try source.read(into: UnsafeMutableRawBufferPointer(rebasing: bytes[..<want])))
                } catch {
                    outcome = .failure(error)
                }
            }
            let count = try outcome.get()
            if count == 0 {
                finished = true
                guard next == ranges.count else { return try fail() }
                return 0
            }
            var index = 0
            while index < count {
                let offset = position + Int64(index)
                if next < ranges.count, ranges[next].offset <= offset {
                    let range = ranges[next]
                    // inside a cut: check its first and last byte, copy nothing
                    let last = min(range.end, position + Int64(count)) - 1
                    if range.offset >= position, !Self.fitsStart(buffer[Int(range.offset - position)], range.kind) {
                        return try fail()
                    }
                    if range.end - 1 <= last, !Self.fitsEnd(buffer[Int(range.end - 1 - position)], range.kind) {
                        return try fail()
                    }
                    index = Int(last - position) + 1
                    if range.end - 1 <= last { next += 1 }
                    continue
                }
                let stop = next < ranges.count ? min(Int(ranges[next].offset - position), count) : count
                buffer.withUnsafeBytes { bytes in
                    UnsafeMutableRawBufferPointer(rebasing: output[written..<(written + stop - index)])
                        .copyMemory(from: UnsafeRawBufferPointer(rebasing: bytes[index..<stop]))
                }
                written += stop - index
                index = stop
            }
            position += Int64(count)
        }
        return written
    }

    private func fail() throws(PartReadError) -> Int {
        if spliceFailure == nil { spliceFailure = .desync }
        finished = true
        throw .sizeMismatch
    }

    private static func fitsStart(_ byte: UInt8, _ kind: SpliceRange.Kind) -> Bool {
        switch kind {
        case .element: byte == UInt8(ascii: "<")
        case .attribute: byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
        }
    }

    private static func fitsEnd(_ byte: UInt8, _ kind: SpliceRange.Kind) -> Bool {
        switch kind {
        case .element: byte == UInt8(ascii: ">")
        case .attribute: byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'")
        }
    }
}

@available(*, unavailable)
extension SplicedSource: Sendable {}

/// Pass 1 state: the source that feeds the lexer with every chunk it hands to libxml2, and the SAX2 handler
/// that compares each start element with the lexer's tag of the same number.
private final class SpliceSession: ByteSource, XMLEventHandler {
    /// One edit, resolved against the vocabulary.
    private struct Plan {
        let elementLocal: [UInt8]
        let keyName: XMLName  // the attribute the selector reads
        let removed: (id: XMLNameID, name: XMLName)?  // nil: the whole element
    }

    /// The edits of one element name by the value they ask for: a part may have as many elements as there are
    /// edits, and each is looked up once. Bytes, not strings: Swift takes "é" and "e\u{301}" for one string.
    private struct Lookup {
        let key: XMLNameID  // the attribute the selectors read
        let ignoresCase: Bool
        var edits: [[UInt8]: [Int]] = [:]

        /// The value of the element, and the edits that ask for it, in their order.
        func matches(_ element: borrowing XMLStartElement) -> (value: String, edits: [Int]) {
            guard let value = element.attribute(key) else { return ("", []) }
            return (value, edits[Array((ignoresCase ? PackageIndex.key(value) : value).utf8)] ?? [])
        }
    }

    private struct Match {
        let edit: Int
        let ordinal: Int
        let attribute: SpliceRange?  // nil: the whole element, known once its end tag is lexed
    }

    let vocabulary: XMLVocabulary
    private let plans: [Plan]
    private let lookups: [XMLNameID: Lookup]
    private let edits: [SpliceEdit]
    private var feed: XMLLexerFeed
    private var started = 0
    private var matches: [Match] = []
    private var counts: [Int]
    private(set) var failure: SpliceError?
    var tamper: ((inout [XMLTagLexer.Tag], inout [Int: XMLTagLexer.Detail]) -> Void)?

    init(edits: [SpliceEdit], source: some ByteSource, limits: ReadLimits) {
        self.edits = edits
        counts = [Int](repeating: 0, count: edits.count)
        var names: [XMLName] = []
        func id(_ name: XMLName) -> XMLNameID {
            if let index = names.firstIndex(of: name) { return XMLNameID(rawValue: Int32(index)) }
            names.append(name)
            return XMLNameID(rawValue: Int32(names.count - 1))
        }
        var plans: [Plan] = []
        var lookups: [XMLNameID: Lookup] = [:]
        for (index, edit) in edits.enumerated() {
            let element: XMLName
            let key: XMLName
            let values: [String]
            var ignoresCase = false
            switch edit.selector {
            case .relationship(let wanted):
                element = XMLName(.packageRelationships, "Relationship")
                key = XMLName(nil, "Id")
                values = [wanted]
            case .contentTypeOverride(let part):
                element = XMLName(.contentTypes, "Override")
                key = XMLName(nil, "PartName")
                values = [part.asciiLowercased]
                ignoresCase = true
            case .pageSetup(let ids):
                element = XMLName(.spreadsheetML, "pageSetup")
                key = XMLName(.officeRelationships, "id")
                values = ids
            }
            let removed: (id: XMLNameID, name: XMLName)? =
                switch edit.removal {
                case .element: nil
                case .attribute(let name): (id: id(name), name: name)
                }
            plans.append(Plan(elementLocal: Array(element.localName.utf8), keyName: key, removed: removed))
            let empty = Lookup(key: id(key), ignoresCase: ignoresCase)
            for value in Set(values.map { Array($0.utf8) }) {
                lookups[id(element), default: empty].edits[value, default: []].append(index)
            }
        }
        vocabulary = XMLVocabulary(names)
        self.plans = plans
        self.lookups = lookups
        var elementNames: [[UInt8]] = []
        var attributeNames: [[UInt8]] = []
        for plan in plans {
            if !elementNames.contains(plan.elementLocal) { elementNames.append(plan.elementLocal) }
            for name in [plan.keyName] + (plan.removed.map { [$0.name] } ?? []) {
                let local = Array(name.localName.utf8)
                if !attributeNames.contains(local) { attributeNames.append(local) }
            }
        }
        // ids and part names are short; a longer value fails its tag, not the memory
        feed = XMLLexerFeed(
            source,
            lexer: XMLTagLexer(
                interestingNames: elementNames, interestingAttributes: attributeNames,
                valueLimit: min(limits.maxTextAccumulationBytes, 64 << 10)))
    }

    var declaresForeignEncoding: Bool { feed.declaresForeignEncoding }

    // MARK: ByteSource — the tee

    func read(into buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
        let count: Int
        do {
            count = try feed.read(into: buffer)
        } catch {
            if feed.isForeign { failure = .unsupportedEncoding }
            throw error
        }
        if count > 0, let tamper { feed.lexer.tamper(tamper) }
        return count
    }

    // MARK: XMLEventHandler — the check

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        guard failure == nil else { return .stop }
        guard let tag = feed.lexer.next(), tag.ordinal == started, tag.depth == element.depth else {
            return desync()
        }
        started += 1
        let name = element.name
        let lookup = name.flatMap { lookups[$0] }
        // a vocabulary element is always one the lexer keeps; an interesting tag in another namespace is not
        guard lookup == nil || (tag.interest != nil && feed.lexer.details[tag.ordinal] != nil) else {
            return desync()
        }
        var marked = false
        let (value, matched) = lookup?.matches(element) ?? ("", [])
        for index in matched {
            let plan = plans[index]
            var removedValue: String?
            if let removed = plan.removed {
                guard let found = element.attribute(removed.id) else { continue }
                removedValue = found
            }
            guard let detail = feed.lexer.details[tag.ordinal], detail.localName == plan.elementLocal, !detail.overflow,
                Self.attribute(plan.keyName, value: value, in: detail) != nil
            else { return desync() }
            var cut: SpliceRange?
            if let removed = plan.removed, let removedValue {
                guard let found = Self.attribute(removed.name, value: removedValue, in: detail) else { return desync() }
                cut = found
            } else if tag.depth == 0 {
                failure = .overlap
                return .stop
            }
            counts[index] += 1
            if counts[index] > edits[index].expectedMatches {
                failure = .matchCount(edit: index, expected: edits[index].expectedMatches, found: counts[index])
                return .stop
            }
            matches.append(Match(edit: index, ordinal: tag.ordinal, attribute: cut))
            marked = true
        }
        if !marked { feed.lexer.forget(tag.ordinal) }
        return .proceed
    }

    private func desync() -> XMLDirective {
        if failure == nil { failure = .desync }
        return .stop
    }

    /// The one attribute of the tag with this name and value. A prefixed attribute is taken for a namespaced
    /// name: the lexer does not resolve prefixes, so two prefixed attributes with the same local name and
    /// value are ambiguous and give nil.
    private static func attribute(_ name: XMLName, value: String, in detail: XMLTagLexer.Detail) -> SpliceRange? {
        let local = Array(name.localName.utf8)
        let wanted = Array(value.utf8)
        let xmlns = Array("xmlns".utf8)
        var found: [SpliceRange] = []
        for attribute in detail.attributes where attribute.localName == local {
            let fits =
                name.namespace == nil
                ? attribute.prefix.isEmpty : !attribute.prefix.isEmpty && attribute.prefix != xmlns
            guard fits, XMLAttributeValue.decode(attribute.rawValue) == wanted else { continue }
            found.append(
                SpliceRange(offset: attribute.start, length: attribute.end - attribute.start, kind: .attribute))
        }
        return found.count == 1 ? found[0] : nil
    }

    // MARK: result

    func finish() throws(SpliceError) -> [SpliceRange] {
        // every start tag of the lexer was a start element of SAX2, and the input ended where a document may
        guard feed.agrees(startTags: started), feed.lexer.next() == nil else { throw .desync }
        for (index, edit) in edits.enumerated() where counts[index] != edit.expectedMatches {
            throw .matchCount(edit: index, expected: edit.expectedMatches, found: counts[index])
        }
        var ranges: [SpliceRange] = []
        for match in matches {
            if let attribute = match.attribute {
                ranges.append(attribute)
                continue
            }
            guard let detail = feed.lexer.details[match.ordinal], let end = detail.end else { throw .desync }
            ranges.append(SpliceRange(offset: detail.start, length: end - detail.start, kind: .element))
        }
        ranges.sort()
        for (first, second) in zip(ranges, ranges.dropFirst()) where second.offset < first.end { throw .overlap }
        return ranges
    }
}

/// What `XMLSplice` and `XMLTagWalk` share: the source that gives the lexer every chunk it hands to libxml2, so
/// the lexer is always ahead of SAX2 by at most what libxml2 holds back.
struct XMLLexerFeed {
    private let source: any ByteSource
    var lexer: XMLTagLexer
    private var head: [UInt8] = []
    /// The first bytes are those of UTF-16, UTF-32 or EBCDIC; `read` has thrown.
    private(set) var isForeign = false

    init(_ source: some ByteSource, lexer: XMLTagLexer) {
        self.source = source
        self.lexer = lexer
    }

    mutating func read(into buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
        let count = try source.read(into: buffer)
        guard count > 0 else { return 0 }
        let bytes = UnsafeRawBufferPointer(rebasing: buffer[..<count])
        if head.count < 4 {
            head.append(contentsOf: bytes.prefix(4 - head.count))
            if Self.isForeignEncoding(head) {
                isForeign = true
                // libxml2 would read this part in another encoding; give it nothing it can parse as such
                throw .xml(line: 0, column: 0, offset: 0)
            }
        }
        lexer.feed(bytes)
        return count
    }

    /// Every start tag of the lexer was a start element of SAX2, and the input ended where a document may.
    func agrees(startTags: Int) -> Bool {
        lexer.finishedCleanly && lexer.tagCount == startTags
    }

    var declaresForeignEncoding: Bool {
        lexer.declaration.map { !Self.declaresUTF8($0) } ?? false
    }

    /// UTF-16 and UTF-32 in either byte order, with or without a byte order mark, and EBCDIC (XML 1.0, appendix F).
    private static func isForeignEncoding(_ head: [UInt8]) -> Bool {
        let signatures: [[UInt8]] = [
            [0xFE, 0xFF], [0xFF, 0xFE], [0x00, 0x00], [0x00, 0x3C], [0x3C, 0x00], [0x4C, 0x6F, 0xA7, 0x94],
        ]
        return signatures.contains { head.count >= $0.count && head.starts(with: $0) }
    }

    /// The `encoding` of an XML declaration is absent or names UTF-8 (XML 1.0 §4.3.3: absent means UTF-8 or 16,
    /// and UTF-16 was refused by its first bytes).
    static func declaresUTF8(_ declaration: [UInt8]) -> Bool {
        let text = String(decoding: declaration, as: UTF8.self)
        guard text.hasPrefix("xml"), let key = text.range(of: "encoding") else { return true }
        let rest = text[key.upperBound...].drop { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" || $0 == "\r\n" }
        guard rest.first == "=" else { return false }
        let quoted = rest.dropFirst().drop { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" || $0 == "\r\n" }
        guard let quote = quoted.first, quote == "\"" || quote == "'" else { return false }
        let value = quoted.dropFirst().prefix { $0 != quote }
        return ["utf-8", "utf8"].contains(value.lowercased())
    }
}

/// Attribute values as SAX2 hands them out (XML 1.0 §3.3.3, CDATA type): references replaced, each white-space
/// character a space, a CR LF pair one space.
enum XMLAttributeValue {
    /// nil: a reference that is not predefined or not a valid character.
    static func decode(_ raw: [UInt8]) -> [UInt8]? {
        var result: [UInt8] = []
        result.reserveCapacity(raw.count)
        var index = 0
        while index < raw.count {
            let byte = raw[index]
            switch byte {
            case 0x0D:
                result.append(0x20)
                index += index + 1 < raw.count && raw[index + 1] == 0x0A ? 2 : 1
            case 0x09, 0x0A:
                result.append(0x20)
                index += 1
            case UInt8(ascii: "&"):
                guard let semicolon = raw[index...].firstIndex(of: UInt8(ascii: ";")),
                    let decoded = reference(raw[(index + 1)..<semicolon])
                else { return nil }
                result.append(contentsOf: decoded)
                index = semicolon + 1
            default:
                result.append(byte)
                index += 1
            }
        }
        return result
    }

    static func reference(_ body: ArraySlice<UInt8>) -> [UInt8]? {
        switch String(decoding: body, as: UTF8.self) {
        case "lt": return [UInt8(ascii: "<")]
        case "gt": return [UInt8(ascii: ">")]
        case "amp": return [UInt8(ascii: "&")]
        case "quot": return [UInt8(ascii: "\"")]
        case "apos": return [UInt8(ascii: "'")]
        case let text where text.hasPrefix("#"):
            let digits = text.dropFirst()
            let value: UInt32? =
                digits.hasPrefix("x") ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits, radix: 10)
            guard let value, let scalar = Unicode.Scalar(value) else { return nil }
            return Array(String(Character(scalar)).utf8)
        default: return nil
        }
    }
}
