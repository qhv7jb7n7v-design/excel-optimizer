/// What a part's text nodes are: the bytes between tags (`.text`), inside `<![CDATA[ ]]>` and inside `<!-- -->`.
package enum XMLNodeKind: Sendable, Hashable {
    case text, cdata, comment
}

/// A name as the lexer saw it: raw bytes, the prefix not resolved to a namespace.
package struct XMLLexedName: Sendable, Hashable {
    package let prefix: [UInt8]
    package let local: [UInt8]

    package init(prefix: [UInt8], local: [UInt8]) {
        self.prefix = prefix
        self.local = local
    }
}

package enum XMLRewriteError: Error, Sendable, Equatable {
    /// The part cannot be read or is not well-formed XML (libxml2, the source, a limit).
    case read(PartReadError)
    /// Neither UTF-8 nor UTF-16 (with a byte order mark, or a declaration that names it), or a declaration that
    /// names another encoding than the bytes have (design 2.6, section 4.2; UTF-16 since 20.12.2026).
    case unsupportedEncoding
    /// The lexer and SAX2 disagree, or the delegate asked for what the lexer does not keep.
    case desync
    /// A text node, comment, CDATA section or attribute value is longer than `maxTextAccumulationBytes`.
    case textTooLong
    /// A replacement has not the length of what it replaces: in bytes of UTF-8, in units of UTF-16 for a UTF-16
    /// part (or is not valid UTF-8 there).
    case replacementLength
    /// A replacement would break the markup around it (`<` in text, the quote in a value, `--` in a comment…).
    case invalidReplacement
    /// The sink failed; the error is its own (a full disk, for one).
    case sink(any Error)
    case cancelled

    package static func == (lhs: Self, rhs: Self) -> Bool {
        switch (lhs, rhs) {
        case (.read(let a), .read(let b)): a == b
        case (.unsupportedEncoding, .unsupportedEncoding), (.desync, .desync), (.textTooLong, .textTooLong),
            (.replacementLength, .replacementLength), (.invalidReplacement, .invalidReplacement),
            (.cancelled, .cancelled):
            true
        case (.sink, .sink): true
        default: false
        }
    }
}

/// The rules of one rewrite: what to replace, never how the part is written. Every call is in document order.
///
/// A replacement has exactly the length of the bytes it replaces. The bytes are raw: references (`&amp;`,
/// `&#x41;`) are not decoded, so a delegate that wants to keep them keeps them.
///
/// A UTF-16 part (design 2.6, 4.2; 20.12.2026) is offered as UTF-8 too, the byte order mark left out; there a
/// replacement has the number of UTF-16 units of what it replaces (a character of the BMP for one of the BMP, a
/// surrogate pair for a pair), so the part keeps its length in bytes. A delegate whose replacements keep the
/// length of every character in UTF-8 keeps it in UTF-16 as well.
package protocol XMLRewriteDelegate {
    /// The names `start(_:)` and the SAX2 context use (ADR-0003, rule 8).
    var vocabulary: XMLVocabulary { get }
    /// Local names, in any namespace, of the elements whose attributes may be replaced. The lexer keeps all
    /// attributes of these tags (and nothing of the others), so keep the list short.
    var attributeElements: [String] { get }

    /// The SAX2 view of the next start tag (namespace resolved, attributes decoded). True: the attributes of this
    /// element are offered next to `rewriteAttribute`; its local name must be in `attributeElements`.
    mutating func start(_ element: borrowing XMLStartElement) -> Bool
    /// One attribute of the element just started, namespace declarations included. `raw` is between the quotes.
    /// nil: keep it.
    mutating func rewriteAttribute(
        of element: XMLLexedName, _ attribute: XMLLexedName, raw: UnsafeBufferPointer<UInt8>
    ) -> [UInt8]?
    /// The end tag of the element `start(_:)` saw last and not yet ended.
    mutating func end()
    /// A text node that is not white space only (inside the root), a CDATA section or a comment, not empty.
    /// nil: keep it. Called after `start(_:)` of the enclosing element and before its `end()`.
    mutating func rewriteText(_ kind: XMLNodeKind, raw: UnsafeBufferPointer<UInt8>) -> [UInt8]?
}

package struct XMLRewriteSummary: Sendable, Equatable {
    /// Written, and read: the same.
    package let bytes: Int64
    package let replacedNodes: Int
    package let replacedAttributes: Int
}

/// Rewrites text nodes and attribute values of an XML part into a sink, every other byte as it was, in one pass
/// (design 2.6, sections 4.2 and 4.4).
///
/// `XMLTagLexer` (capture mode) and libxml2 read the same chunks. The lexer says where text nodes, comments,
/// CDATA sections and the attributes of interesting tags are; SAX2 says what the elements are. Each start tag is
/// compared with the SAX2 event of the same number, as in `XMLSplice`; any disagreement is `desync`.
/// The delegate decides, then the bytes before the first undecided node are written. At most one chunk plus one
/// node (or tag) is held back: a node longer than `maxTextAccumulationBytes` is `textTooLong`, not buffered.
///
/// UTF-16 (LE or BE, with a byte order mark, or without one and with a declaration that names UTF-16): libxml2
/// gets the raw bytes and finds the encoding itself — `xmlCreatePushParserCtxt` receives the first four bytes and
/// detects the mark or `<?` in UTF-16 (`xmlDetectCharEncoding`), then decodes with its built-in UTF-16 decoder
/// (no iconv), with the same options and limits as for UTF-8 (ADR-0003). The lexer and the delegate get the part
/// transcoded to UTF-8 (`UTF16ToUTF8`); the output is transcoded back in the part's byte order, the mark first.
/// The transcoding is lossless, so every byte outside the replacements is written as it was read.
package enum XMLRewrite {
    package static func run<Delegate: XMLRewriteDelegate>(
        _ delegate: inout Delegate, from source: some ByteSource, to sink: some ByteSink, limits: ReadLimits
    ) throws(XMLRewriteError) -> XMLRewriteSummary {
        try run(&delegate, from: source, to: sink, limits: limits, tamper: nil)
    }

    /// `tamper` lets tests break the lexer after each chunk.
    static func run<Delegate: XMLRewriteDelegate>(
        _ delegate: inout Delegate, from source: some ByteSource, to sink: some ByteSink, limits: ReadLimits,
        tamper: ((inout [XMLTagLexer.Event], inout [Int: XMLTagLexer.Detail]) -> Void)?
    ) throws(XMLRewriteError) -> XMLRewriteSummary {
        let session = RewriteSession(delegate, source: source, sink: sink, limits: limits)
        session.tamper = tamper
        defer { delegate = session.delegate }
        let summary: XMLParseSummary
        do {
            summary = try XMLReader(vocabulary: session.delegate.vocabulary, limits: limits)
                .parse(session, handler: session)
        } catch {
            if let failure = session.failure { throw failure }
            throw .read(error)
        }
        if summary.cancelled { throw .cancelled }
        if !session.declarationAgrees { throw .unsupportedEncoding }
        if let failure = session.failure { throw failure }
        return try session.finish()
    }
}

private struct Replacement {
    let start: Int64
    let end: Int64
    let bytes: [UInt8]
}

private final class RewriteSession<Delegate: XMLRewriteDelegate, Sink: ByteSink>: ByteSource, XMLEventHandler {
    private let source: any ByteSource
    private let sink: Sink
    private var lexer: XMLTagLexer
    var delegate: Delegate
    private var started = 0
    private(set) var failure: XMLRewriteError?
    var tamper: ((inout [XMLTagLexer.Event], inout [Int: XMLTagLexer.Detail]) -> Void)?
    private var head: [UInt8] = []
    /// Known once the first four bytes are read (or the part ended before them).
    private var encoding: XMLByteEncoding?
    /// Raw bytes read before the encoding was known.
    private var undecided: [UInt8] = []
    private var decoder = UTF16ToUTF8(.utf8)
    private var encoder = UTF8ToUTF16(bigEndian: false)
    private var transcoded: [UInt8] = []
    private var encoded: [UInt8] = []
    /// Raw bytes read and written (UTF-16 only: there they are not the lexer's positions).
    private var rawRead: Int64 = 0
    private var rawWritten: Int64 = 0

    /// Input bytes from `pendingBase` on, not written yet.
    private var pending: [UInt8] = []
    private var pendingBase: Int64 = 0
    private let pendingLimit: Int
    private var replacements: [Replacement] = []
    private var replacementHead = 0
    private var output: [UInt8] = []
    private var replacedNodes = 0
    private var replacedAttributes = 0

    init(_ delegate: Delegate, source: some ByteSource, sink: Sink, limits: ReadLimits) {
        self.source = source
        self.sink = sink
        self.delegate = delegate
        let valueLimit = max(limits.maxTextAccumulationBytes, 1)
        lexer = XMLTagLexer(
            interestingNames: delegate.attributeElements.map { Array($0.utf8) }, interestingAttributes: [],
            valueLimit: valueLimit, capturesNodes: true)
        // a node, a tag with its attributes, and the chunk in which they end
        pendingLimit = 4 * valueLimit + 2 * max(limits.xmlChunkBytes, 4) + (64 << 10)
    }

    var declarationAgrees: Bool {
        (encoding ?? .utf8).accepts(declaration: lexer.declaration)
    }

    private var isUTF16: Bool {
        if case .utf16 = encoding { true } else { false }
    }

    // MARK: ByteSource — the tee

    func read(into buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
        if failure != nil { throw abort() }
        // libxml2 has parsed everything read so far: the SAX2 events of the earlier chunks are in
        processNonStart()
        if failure == nil, !lexer.failed { release(to: lexer.holdOffset) }
        if failure != nil { throw abort() }
        let count = try source.read(into: buffer)
        guard count > 0 else {
            // a part shorter than four bytes: decided at its end
            if encoding == nil {
                try decide()
                try feed(undecided, utf8: false)
                undecided = []
            }
            return 0
        }
        let bytes = UnsafeRawBufferPointer(rebasing: buffer[..<count])
        rawRead += Int64(count)
        if encoding == nil {
            head.append(contentsOf: bytes.prefix(4 - head.count))
            guard head.count >= 4 else {
                undecided.append(contentsOf: bytes)
                return count
            }
            try decide()
            if !undecided.isEmpty {
                undecided.append(contentsOf: bytes)
                try feed(undecided, utf8: false)
                undecided = []
                return count
            }
        }
        try feed(bytes)
        return count
    }

    private func decide() throws(PartReadError) {
        let sniffed = XMLByteEncoding.sniff(head)
        encoding = sniffed
        switch sniffed {
        case .unsupported:
            failure = .unsupportedEncoding
            throw abort()
        case .utf16(let bigEndian, _):
            decoder = UTF16ToUTF8(sniffed)
            encoder = UTF8ToUTF16(bigEndian: bigEndian)
        case .utf8:
            break
        }
    }

    /// The lexer and the pending bytes get UTF-8: the part's own bytes, or the UTF-16 ones transcoded.
    private func feed(_ raw: UnsafeRawBufferPointer) throws(PartReadError) {
        guard isUTF16 else { return try feedUTF8(raw) }
        transcoded.removeAll(keepingCapacity: true)
        decoder.decode(raw, into: &transcoded)
        if decoder.failed {
            // not UTF-16: libxml2 refuses it as well
            failure = .read(.xml(line: 0, column: 0, offset: 0))
            throw abort()
        }
        try feed(transcoded, utf8: true)
    }

    /// `withUnsafeBytes` does not throw typed errors.
    private func feed(_ array: [UInt8], utf8: Bool) throws(PartReadError) {
        var thrown: PartReadError?
        array.withUnsafeBytes { bytes in
            do throws(PartReadError) {
                if utf8 { try feedUTF8(bytes) } else { try feed(bytes) }
            } catch {
                thrown = error
            }
        }
        if let thrown { throw thrown }
    }

    private func feedUTF8(_ bytes: UnsafeRawBufferPointer) throws(PartReadError) {
        lexer.feed(bytes)
        if let tamper { lexer.tamperEvents(tamper) }
        if lexer.overflowed {
            failure = .textTooLong
            throw abort()
        }
        // a lexer that failed disagrees with libxml2, or the part is no XML: libxml2 reports the second,
        // `finish` the first. Nothing more is written either way.
        if !lexer.failed {
            pending.append(contentsOf: bytes)
            if pending.count > pendingLimit {
                failure = .textTooLong
                throw abort()
            }
        }
    }

    private func abort() -> PartReadError {
        .xml(line: 0, column: 0, offset: 0)
    }

    // MARK: XMLEventHandler — the check and the attributes

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        guard failure == nil else { return .stop }
        processNonStart()
        guard failure == nil else { return .stop }
        guard let event = lexer.peek(), event.kind == .start, event.ordinal == started, event.depth == element.depth
        else { return fail(.desync) }
        lexer.pop()
        started += 1
        if delegate.start(element) {
            guard let detail = lexer.details[event.ordinal] else { return fail(.desync) }
            guard !detail.overflow else { return fail(.textTooLong) }
            let name = XMLLexedName(prefix: detail.prefix, local: detail.localName)
            for attribute in detail.attributes {
                guard replace(attribute, of: name) else { return .stop }
            }
        }
        lexer.forget(event.ordinal)
        return .proceed
    }

    private func fail(_ error: XMLRewriteError) -> XMLDirective {
        setFailure(error)
        return .stop
    }

    private func setFailure(_ error: XMLRewriteError) {
        if failure == nil { failure = error }
    }

    private func refuse(_ error: XMLRewriteError) -> Bool {
        setFailure(error)
        return false
    }

    private func replace(_ attribute: XMLTagLexer.Attribute, of element: XMLLexedName) -> Bool {
        let name = XMLLexedName(prefix: attribute.prefix, local: attribute.localName)
        let result = attribute.rawValue.withUnsafeBufferPointer {
            delegate.rewriteAttribute(of: element, name, raw: $0)
        }
        guard let bytes = result else { return true }
        let end = attribute.end - 1  // the closing quote
        let start = end - Int64(attribute.rawValue.count)
        guard start >= pendingBase, end - pendingBase < Int64(pending.count) else { return refuse(.desync) }
        guard sameLength(bytes, attribute.rawValue) else { return refuse(.replacementLength) }
        let quote = pending[Int(end - pendingBase)]
        guard quote == UInt8(ascii: "\"") || quote == UInt8(ascii: "'") else { return refuse(.desync) }
        guard !bytes.contains(UInt8(ascii: "<")), !bytes.contains(quote) else { return refuse(.invalidReplacement) }
        replacedAttributes += 1
        return append(Replacement(start: start, end: end, bytes: bytes))
    }

    // MARK: nodes

    /// The events up to the next start tag: SAX2 has not reached that one, or is in it.
    private func processNonStart() {
        while failure == nil, let event = lexer.peek(), event.kind != .start {
            lexer.pop()
            switch event.kind {
            case .start: break
            case .end: delegate.end()
            case .text, .cdata, .comment:
                let first = event.contentStart - pendingBase
                let last = event.contentEnd - pendingBase
                guard first >= 0, first < last, last <= Int64(pending.count) else {
                    setFailure(.desync)
                    return
                }
                let kind: XMLNodeKind = event.kind == .text ? .text : event.kind == .cdata ? .cdata : .comment
                let result = pending.withUnsafeBufferPointer {
                    delegate.rewriteText(kind, raw: UnsafeBufferPointer(rebasing: $0[Int(first)..<Int(last)]))
                }
                guard let bytes = result else { continue }
                let same = pending.withUnsafeBufferPointer {
                    sameLength(bytes, UnsafeBufferPointer(rebasing: $0[Int(first)..<Int(last)]))
                }
                guard same else {
                    setFailure(.replacementLength)
                    return
                }
                guard Self.isValid(bytes, as: kind) else {
                    setFailure(.invalidReplacement)
                    return
                }
                replacedNodes += 1
                _ = append(Replacement(start: event.contentStart, end: event.contentEnd, bytes: bytes))
            }
        }
    }

    /// UTF-8: the same bytes. UTF-16: the same units, so the same bytes once written (and valid UTF-8).
    private func sameLength(_ replacement: [UInt8], _ original: some Collection<UInt8>) -> Bool {
        guard isUTF16 else { return replacement.count == original.count }
        guard let count = XMLByteEncoding.utf16Count(replacement) else { return false }
        return count == XMLByteEncoding.utf16Count(original)
    }

    /// What a replacement must not contain so that the markup around it stays what it was.
    private static func isValid(_ bytes: [UInt8], as kind: XMLNodeKind) -> Bool {
        switch kind {
        case .text:
            return !bytes.contains(UInt8(ascii: "<"))
        case .cdata:
            // "]]>" would end the section, in the replacement or with the bytes after it
            return !containsRun(bytes, [0x5D, 0x5D, 0x3E])
        case .comment:
            return !containsRun(bytes, [0x2D, 0x2D]) && bytes.last != UInt8(ascii: "-")
        }
    }

    private static func containsRun(_ bytes: [UInt8], _ run: [UInt8]) -> Bool {
        guard bytes.count >= run.count else { return false }
        var index = 0
        while index + run.count <= bytes.count {
            if bytes[index] == run[0], Array(bytes[index..<index + run.count]) == run { return true }
            index += 1
        }
        return false
    }

    private func append(_ replacement: Replacement) -> Bool {
        // cuts come in document order and never overlap: a delegate cannot change that, a lexer error can
        if let last = replacements.last, replacement.start < last.end {
            setFailure(.desync)
            return false
        }
        replacements.append(replacement)
        return true
    }

    // MARK: output

    /// Writes the input up to `safe` with the replacements; every one of them lies before it.
    private func release(to safe: Int64) {
        guard failure == nil, safe > pendingBase else { return }
        let end = Int(safe - pendingBase)
        guard end <= pending.count else {
            setFailure(.desync)
            return
        }
        output.removeAll(keepingCapacity: true)
        output.reserveCapacity(end)
        var cursor = 0
        while replacementHead < replacements.count, replacements[replacementHead].start < safe {
            let replacement = replacements[replacementHead]
            let first = Int(replacement.start - pendingBase)
            let last = Int(replacement.end - pendingBase)
            guard first >= cursor, last <= end else {
                setFailure(.desync)
                return
            }
            output.append(contentsOf: pending[cursor..<first])
            output.append(contentsOf: replacement.bytes)
            cursor = last
            replacementHead += 1
        }
        output.append(contentsOf: pending[cursor..<end])
        do {
            if isUTF16 {
                encoded.removeAll(keepingCapacity: true)
                if rawWritten == 0 { encoded.append(contentsOf: encoding?.bom ?? []) }
                encoder.encode(output, into: &encoded)
                guard !encoder.failed else {
                    setFailure(.replacementLength)
                    return
                }
                try sink.write(encoded)
                rawWritten += Int64(encoded.count)
            } else {
                try sink.write(output)
            }
        } catch {
            failure = .sink(error)
            return
        }
        pending.removeFirst(end)
        pendingBase = safe
        if replacementHead > 0 {
            replacements.removeFirst(replacementHead)
            replacementHead = 0
        }
    }

    // MARK: result

    func finish() throws(XMLRewriteError) -> XMLRewriteSummary {
        if lexer.overflowed { throw .textTooLong }
        processNonStart()
        if let failure { throw failure }
        // every start tag of the lexer was a start element of SAX2, and the input ended where a document may
        guard lexer.finishedCleanly, lexer.tagCount == started, lexer.peek() == nil else { throw .desync }
        release(to: lexer.position)
        if let failure { throw failure }
        guard pending.isEmpty, replacementHead == replacements.count, pendingBase == lexer.position else {
            throw .desync
        }
        var bytes = pendingBase
        if isUTF16 {
            // every character whole, and as many bytes written as read
            guard decoder.isAtBoundary, encoder.isAtBoundary else { throw .desync }
            guard rawWritten == rawRead else { throw .replacementLength }
            bytes = rawWritten
        }
        return XMLRewriteSummary(
            bytes: bytes, replacedNodes: replacedNodes, replacedAttributes: replacedAttributes)
    }
}
