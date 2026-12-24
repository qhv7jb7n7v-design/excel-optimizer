import CXML

/// The only XML reader of the project: libxml2 SAX2 push, `XML_PARSE_NONET`, no DTD (ADR-0003).
public struct XMLReader: Sendable {
    private let vocabulary: XMLVocabulary
    private let limits: ReadLimits
    private let stopsOnCancellation: Bool

    /// `stopsOnCancellation` false: a short metadata part is always read to its end. A cancelled task
    /// would otherwise get half of it and judge the file by that half.
    public init(vocabulary: XMLVocabulary, limits: ReadLimits, stopsOnCancellation: Bool = true) {
        LibXML2.ensureInitialized
        self.vocabulary = vocabulary
        self.limits = limits
        self.stopsOnCancellation = stopsOnCancellation
    }

    public func parse(
        _ source: some ByteSource, handler: some XMLEventHandler
    ) throws(PartReadError) -> XMLParseSummary {
        let state = SAXState(handler: handler, limits: limits)
        state.stopsOnCancellation = stopsOnCancellation
        var sax = SAXState.callbacks()
        // libxml2 takes an Int32 length; more than a few MiB per chunk has no use
        let capacity = min(max(limits.xmlChunkBytes, 4), 16 << 20)
        var chunk = [UInt8](repeating: 0, count: capacity)
        var consumed: Int64 = 0

        var count = try Self.pull(source, into: &chunk, at: 0)
        // fill the first four bytes: libxml2 detects the encoding from them (BOM)
        while count > 0, count < 4 {
            let more = try Self.pull(source, into: &chunk, at: count)
            if more == 0 { break }
            count += more
        }
        consumed += Int64(count)
        let head = min(count, 4)
        let created = chunk.withUnsafeBytes { bytes in
            xmlCreatePushParserCtxt(
                &sax, Unmanaged.passUnretained(state).toOpaque(),
                bytes.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(head), nil)
        }
        guard let context = created else { throw PartReadError.xml(line: 0, column: 0, offset: 0) }
        defer {
            if let document = context.pointee.myDoc { xmlFreeDoc(document) }
            xmlFreeParserCtxt(context)
            state.context = nil
            // the callbacks reach the state without retaining it
            withExtendedLifetime(state) {}
        }
        xmlCtxtUseOptions(context, Int32(XML_PARSE_NONET.rawValue))
        state.context = context
        state.intern(vocabulary, dictionary: context.pointee.dict)

        var tags = chunk.withUnsafeBytes {
            TagGuard(limits: limits, head: UnsafeRawBufferPointer(rebasing: $0[..<head]))
        }
        var start = head
        var cancelled = false
        while true {
            let terminate = count == 0
            // up to a tag past the limits the part is read as usual: the handler may need no more of it
            let refused = chunk.withUnsafeBytes { tags.scan(UnsafeRawBufferPointer(rebasing: $0[..<count])) }
            let readable = refused.map { max($0, start) } ?? count
            let status = chunk.withUnsafeBytes { bytes in
                xmlParseChunk(
                    context, bytes.baseAddress.map { $0.assumingMemoryBound(to: CChar.self) + start },
                    Int32(readable - start), terminate ? 1 : 0)
            }
            try state.check(status: status, source: source, buffer: &chunk)
            if state.stopped || terminate { break }
            if stopsOnCancellation, Task.isCancelled {
                cancelled = true
                break
            }
            if refused != nil || TagGuard.isPastLimits(unread: context, limits) { throw .limitExceeded(.tag) }
            start = 0
            count = try Self.pull(source, into: &chunk, at: 0)
            consumed += Int64(count)
        }

        if !state.stopped, !cancelled, context.pointee.wellFormed != 1 || state.rootName == nil {
            throw state.position()
        }
        return XMLParseSummary(
            rootName: state.rootName, rootConformance: state.rootConformance, stoppedEarly: state.stopped,
            cancelled: cancelled, bytesConsumed: consumed)
    }

    private static func pull(
        _ source: some ByteSource, into chunk: inout [UInt8], at offset: Int
    ) throws(PartReadError) -> Int {
        var outcome: Result<Int, PartReadError> = .success(0)
        chunk.withUnsafeMutableBytes { bytes in
            do throws(PartReadError) {
                outcome = .success(
                    try source.read(into: UnsafeMutableRawBufferPointer(rebasing: bytes[offset...])))
            } catch {
                outcome = .failure(error)
            }
        }
        return try outcome.get()
    }
}
