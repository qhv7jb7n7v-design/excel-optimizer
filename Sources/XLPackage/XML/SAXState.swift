import CXML

/// Everything one parse needs inside the C callbacks. Created, used and freed in one task.
final class SAXState {
    /// A vocabulary name as two numbers: its interned pointer and its namespace code.
    private struct Entry {
        let local: UnsafePointer<xmlChar>
        let code: Int
        let id: XMLNameID
    }

    private struct Namespace {
        let uri: UnsafePointer<xmlChar>
        let code: Int  // the same for the Transitional and the Strict URI of one pair
        let namespace: XMLNamespace
        let conformance: Conformance?
    }

    private static let noNamespace = -1

    /// What the callbacks touch for every element and attribute. It lives behind a pointer: memory reached
    /// that way has no dynamic exclusivity checks, which cost 30 % of the speed on class properties.
    private struct Hot {
        var stopped = false
        var failure: PartReadError?
        var names: [Entry] = []
        var namesByID: [Entry?] = []
        var namespaces: [Namespace] = []
        var knownCount = 0
        // Index in `namespaces` of every URI that is not known, after the known ones.
        var unknownNamespaces: [UnsafePointer<xmlChar>: Int] = [:]
        var depth = 0  // of the next element
        var skipDepth: Int?  // depth of the element whose subtree is skipped
        var textDepth: Int?  // depth of the element whose text is collected
        var textName: XMLNameID?
        var textBytes: [UInt8] = []
        var hasRun = false  // something of the text since the last tag is in `runBytes`
        var runBytes: [UInt8] = []
    }

    /// Allocated here, freed in `deinit`: lives exactly as long as the state.
    private let hot: UnsafeMutablePointer<Hot>

    var context: xmlParserCtxtPtr?
    var stopsOnCancellation = true
    var stopped: Bool { hot.pointee.stopped }
    private(set) var rootName: XMLName?
    private(set) var rootConformance: Conformance?
    /// What the root declares, with or without a prefix.
    fileprivate private(set) var rootNamespaces: [String] = []

    /// The handler's methods bound to its concrete type: calling through `any XMLEventHandler` on every
    /// element is measurably slower.
    private let onStart: (borrowing XMLStartElement) -> XMLDirective
    private let onEnd: (XMLNameID?, Int) -> XMLDirective
    private let onText: (String, XMLNameID?, Int) -> XMLDirective
    private let wantsRuns: () -> Bool
    private let onRun: (String, Int) -> XMLDirective
    /// nil: the handler does not take pieces.
    private let onPiece: ((UnsafeBufferPointer<UInt8>) -> Void)?
    private let textLimit: Int
    private let drainLimit: Int64
    private let depthLimit: Int
    private let unknownNamespaceLimit: Int

    init<Handler: XMLEventHandler>(handler: Handler, limits: ReadLimits) {
        onStart = { element in handler.start(element) }
        onEnd = { name, depth in handler.end(name, depth: depth) }
        onText = { value, name, depth in handler.text(value, of: name, depth: depth) }
        wantsRuns = { handler.wantsTextRuns }
        onRun = { value, depth in handler.textRun(value, depth: depth) }
        onPiece = handler.takesTextPieces ? { bytes in handler.textPiece(bytes) } : nil
        textLimit = limits.maxTextAccumulationBytes
        drainLimit = limits.maxBytesAfterXMLError
        depthLimit = limits.maxXMLDepth
        unknownNamespaceLimit = limits.maxUnknownNamespaces
        hot = .allocate(capacity: 1)
        hot.initialize(to: Hot())
    }

    deinit {
        hot.deinitialize(count: 1)
        hot.deallocate()
    }

    func intern(_ vocabulary: XMLVocabulary, dictionary: xmlDictPtr?) {
        func lookup(_ string: String) -> UnsafePointer<xmlChar>? {
            var bytes = Array(string.utf8)
            bytes.append(0)
            return bytes.withUnsafeBufferPointer { buffer in
                buffer.baseAddress.flatMap { xmlDictLookup(dictionary, $0, -1) }
            }
        }
        var codes: [XMLNamespace: Int] = [:]
        for entry in XMLNamespace.known {
            guard let uri = lookup(entry.uri) else { continue }
            let code = codes[entry.namespace] ?? codes.count
            codes[entry.namespace] = code
            hot.pointee.namespaces.append(
                Namespace(uri: uri, code: code, namespace: entry.namespace, conformance: entry.conformance))
        }
        hot.pointee.knownCount = hot.pointee.namespaces.count
        hot.pointee.namesByID = [Entry?](repeating: nil, count: vocabulary.names.count)
        for name in vocabulary.names {
            // unknown namespaces have no code here, so their names never match
            let code: Int? = name.namespace.map { codes[$0] } ?? Self.noNamespace
            guard let code, let id = vocabulary.id(of: name), let local = lookup(name.localName) else { continue }
            let entry = Entry(local: local, code: code, id: id)
            hot.pointee.names.append(entry)
            hot.pointee.namesByID[Int(id.rawValue)] = entry
        }
    }

    // MARK: names

    /// Index in `namespaces`, nil for no namespace.
    private func namespaceIndex(of uri: UnsafePointer<xmlChar>?) -> Int? {
        guard let uri else { return nil }
        var index = 0
        while index < hot.pointee.knownCount {
            if hot.pointee.namespaces[index].uri == uri { return index }
            index += 1
        }
        // libxml2 interns URIs, so a new pointer is a new URI
        if let found = hot.pointee.unknownNamespaces[uri] { return found }
        let number = UInt32(truncatingIfNeeded: hot.pointee.unknownNamespaces.count + 1)
        hot.pointee.namespaces.append(
            Namespace(uri: uri, code: -1 - Int(number), namespace: .other(number), conformance: nil))
        hot.pointee.unknownNamespaces[uri] = hot.pointee.namespaces.count - 1
        // Past the limit the URI still gets its own entry, so that it cannot pass for "no namespace".
        if hot.pointee.unknownNamespaces.count > unknownNamespaceLimit {
            fail(.limitExceeded(.namespaces))
            stopParser()
        }
        return hot.pointee.namespaces.count - 1
    }

    private func id(local: UnsafePointer<xmlChar>, code: Int) -> XMLNameID? {
        var index = 0
        while index < hot.pointee.names.count {
            if hot.pointee.names[index].local == local, hot.pointee.names[index].code == code {
                return hot.pointee.names[index].id
            }
            index += 1
        }
        return nil
    }

    // MARK: errors

    /// The error at the current position of the parser.
    func position(line: Int? = nil, column: Int? = nil) -> PartReadError {
        guard let context else { return .xml(line: line ?? 0, column: column ?? 0, offset: 0) }
        return .xml(
            line: line ?? Int(context.pointee.input?.pointee.line ?? 0),
            column: column ?? Int(context.pointee.input?.pointee.col ?? 0),
            offset: Int64(max(xmlByteConsumed(context), 0)))
    }

    private func fail(_ error: PartReadError) {
        if hot.pointee.failure == nil { hot.pointee.failure = error }
    }

    private func stopParser() {
        if let context { xmlStopParser(context) }
    }

    /// Order of ADR-0003, rule 7: our own reasons, then the source, then libxml2.
    func check(status: Int32, source: some ByteSource, buffer: inout [UInt8]) throws(PartReadError) {
        if let failure = hot.pointee.failure {
            if case .xml = failure { try drain(source, buffer: &buffer) }
            throw failure
        }
        if hot.pointee.stopped { return }
        if status != 0 {
            let error = position()
            try drain(source, buffer: &buffer)
            throw error
        }
    }

    /// Damaged data often breaks the XML before the part ends. Reading on finds the real reason (CRC).
    /// Reading stops after `drainLimit` bytes, so a broken start of a huge part does not cost all of it; the
    /// XML error then stands, the CRC unchecked. The end of a prefix is not such a reason: it is our own cut, and the XML error stands.
    private func drain(_ source: some ByteSource, buffer: inout [UInt8]) throws(PartReadError) {
        var outcome: Result<Void, PartReadError> = .success(())
        buffer.withUnsafeMutableBytes { bytes in
            do throws(PartReadError) {
                var left = drainLimit
                while left > 0, !(stopsOnCancellation && Task.isCancelled) {
                    let window = bytes[..<Int(min(Int64(bytes.count), left))]
                    let count = try source.read(into: UnsafeMutableRawBufferPointer(rebasing: window))
                    if count == 0 { break }
                    left -= Int64(count)
                }
            } catch {
                if error != .limitExceeded(.prefix) { outcome = .failure(error) }
            }
        }
        try outcome.get()
    }

    // MARK: events

    private var ignoresEvents: Bool { hot.pointee.stopped || hot.pointee.failure != nil }

    private func apply(_ directive: XMLDirective) {
        if directive == .stop {
            hot.pointee.stopped = true
            stopParser()
        }
    }

    private func startElement(
        local: UnsafePointer<xmlChar>, uri: UnsafePointer<xmlChar>?, attributeCount: Int,
        attributes: UnsafeMutablePointer<UnsafePointer<xmlChar>?>?
    ) {
        guard !ignoresEvents else { return }
        let current = hot.pointee.depth
        if hot.pointee.hasRun {
            guard endRun(depth: current - 1) else { return }
        }
        guard current < depthLimit else {
            fail(.limitExceeded(.depth))
            stopParser()
            return
        }
        hot.pointee.depth += 1
        guard hot.pointee.skipDepth == nil else { return }
        let found = namespaceIndex(of: uri).map { hot.pointee.namespaces[$0] }
        guard hot.pointee.failure == nil else { return }
        if current == 0 {
            rootName = XMLName(found?.namespace, String(cString: local))
            rootConformance = found?.conformance
        }
        let element = XMLStartElement(
            state: Unmanaged.passUnretained(self), name: id(local: local, code: found?.code ?? Self.noNamespace),
            namespace: found?.namespace, conformance: found?.conformance, depth: current,
            attributeCount: attributeCount, attributes: attributes)
        let name = element.name
        let directive = onStart(element)
        switch directive {
        case .proceed: break
        case .skipChildren: hot.pointee.skipDepth = current
        case .collectText:
            if hot.pointee.textDepth == nil {
                hot.pointee.textDepth = current
                hot.pointee.textName = name
                hot.pointee.textBytes.removeAll(keepingCapacity: true)
            }
        case .stop: apply(directive)
        }
    }

    private func endElement(local: UnsafePointer<xmlChar>, uri: UnsafePointer<xmlChar>?) {
        guard !ignoresEvents else { return }
        hot.pointee.depth -= 1
        if let skipped = hot.pointee.skipDepth {
            guard hot.pointee.depth == skipped else { return }
            hot.pointee.skipDepth = nil
        }
        if hot.pointee.hasRun {
            guard endRun(depth: hot.pointee.depth) else { return }
        }
        let code = namespaceIndex(of: uri).map { hot.pointee.namespaces[$0].code } ?? Self.noNamespace
        guard hot.pointee.failure == nil else { return }
        let name = id(local: local, code: code)
        if hot.pointee.textDepth == hot.pointee.depth {
            hot.pointee.textDepth = nil
            guard let text = String(validating: hot.pointee.textBytes, as: UTF8.self) else {
                fail(position())
                stopParser()
                return
            }
            apply(onText(text, hot.pointee.textName, hot.pointee.depth))
            if hot.pointee.stopped { return }
        }
        apply(onEnd(name, hot.pointee.depth))
    }

    private func characters(_ bytes: UnsafePointer<xmlChar>, count: Int) {
        guard !ignoresEvents, hot.pointee.skipDepth == nil, count > 0 else { return }
        let added = UnsafeBufferPointer(start: bytes, count: count)
        if let onPiece { onPiece(added) }
        if hot.pointee.textDepth != nil {
            guard count <= textLimit - hot.pointee.textBytes.count else { return failText() }
            hot.pointee.textBytes.append(contentsOf: added)
        }
        guard wantsRuns() else { return }
        guard count <= textLimit - hot.pointee.runBytes.count else { return failText() }
        hot.pointee.runBytes.append(contentsOf: added)
        hot.pointee.hasRun = true
    }

    private func failText() {
        fail(.limitExceeded(.text))
        stopParser()
    }

    /// Hands the text since the last tag on. False: the event of the tag that ends it is not to be told.
    private func endRun(depth: Int) -> Bool {
        let text = String(validating: hot.pointee.runBytes, as: UTF8.self)
        hot.pointee.hasRun = false
        hot.pointee.runBytes.removeAll(keepingCapacity: true)
        guard let text else {
            fail(position())
            stopParser()
            return false
        }
        apply(onRun(text, depth))
        return !hot.pointee.stopped
    }

    /// SAX2 keeps "&" of an attribute value as "&#38;" while entities are not substituted. Every "&"
    /// comes out that way, so the replacement is exact.
    fileprivate func decodeAttribute(_ begin: UnsafePointer<xmlChar>, _ end: UnsafePointer<xmlChar>) -> String? {
        let raw = UnsafeBufferPointer(start: begin, count: max(end - begin, 0))
        var decoded: [UInt8]?
        if raw.contains(UInt8(ascii: "&")) {
            let marker = Array("&#38;".utf8)
            var result: [UInt8] = []
            var index = 0
            while index < raw.count {
                if index + marker.count <= raw.count, raw[index..<index + marker.count].elementsEqual(marker) {
                    result.append(UInt8(ascii: "&"))
                    index += marker.count
                } else {
                    result.append(raw[index])
                    index += 1
                }
            }
            decoded = result
        }
        let value =
            decoded.map { String(validating: $0, as: UTF8.self) } ?? String(validating: raw, as: UTF8.self)
        if value == nil {
            fail(position())
            stopParser()
        }
        return value
    }

    fileprivate func attributeIndex(
        _ id: XMLNameID, count: Int, attributes: UnsafeMutablePointer<UnsafePointer<xmlChar>?>
    ) -> Int? {
        let position = Int(id.rawValue)
        guard position >= 0, position < hot.pointee.namesByID.count, let wanted = hot.pointee.namesByID[position] else {
            return nil
        }
        // five pointers per attribute: localname, prefix, URI, begin and end of the value
        var index = 0
        while index < count {
            if attributes[index * 5] == wanted.local {
                let code =
                    namespaceIndex(of: attributes[index * 5 + 2]).map { hot.pointee.namespaces[$0].code }
                    ?? Self.noNamespace
                if code == wanted.code { return index }
            }
            index += 1
        }
        return nil
    }

    /// Every attribute of the element whose namespace is `namespace` (any local name, any prefix), values decoded.
    fileprivate func attributes(
        in namespace: XMLNamespace, count: Int, attributes: UnsafeMutablePointer<UnsafePointer<xmlChar>?>
    ) -> [(localName: String, value: String)] {
        var found: [(localName: String, value: String)] = []
        var index = 0
        while index < count {
            if let uriIndex = namespaceIndex(of: attributes[index * 5 + 2]),
                hot.pointee.namespaces[uriIndex].namespace == namespace,
                let begin = attributes[index * 5 + 3], let end = attributes[index * 5 + 4],
                let value = decodeAttribute(begin, end), let local = attributes[index * 5]
            {
                found.append((String(cString: local), value))
            }
            index += 1
        }
        return found
    }

    fileprivate func forEachNamedAttribute(
        count: Int, attributes: UnsafeMutablePointer<UnsafePointer<xmlChar>?>,
        _ body: (String, String?, String) -> Void
    ) {
        for index in 0..<count {
            guard let local = attributes[index * 5], let begin = attributes[index * 5 + 3],
                let end = attributes[index * 5 + 4], let value = decodeAttribute(begin, end)
            else { return }
            body(String(cString: local), attributes[index * 5 + 2].map { String(cString: $0) }, value)
        }
    }

    fileprivate func forEachAttribute(
        count: Int, attributes: UnsafeMutablePointer<UnsafePointer<xmlChar>?>,
        _ body: (XMLNameID?, XMLNamespace?, String) -> Void
    ) {
        for index in 0..<count {
            let namespace = namespaceIndex(of: attributes[index * 5 + 2]).map { hot.pointee.namespaces[$0] }
            guard hot.pointee.failure == nil, let local = attributes[index * 5], let begin = attributes[index * 5 + 3],
                let end = attributes[index * 5 + 4], let value = decodeAttribute(begin, end)
            else { return }
            body(id(local: local, code: namespace?.code ?? Self.noNamespace), namespace?.namespace, value)
        }
    }

    // MARK: libxml2

    private static func state(_ raw: UnsafeMutableRawPointer) -> SAXState {
        Unmanaged<SAXState>.fromOpaque(raw).takeUnretainedValue()
    }

    static func callbacks() -> xmlSAXHandler {
        var sax = xmlSAXHandler()
        sax.initialized = UInt32(XML_SAX2_MAGIC)
        // DTD is refused as a whole, before any declaration is read (ADR-0003, rule 3).
        sax.internalSubset = { raw, _, _, _ in
            guard let raw else { return }
            let state = SAXState.state(raw)
            state.hot.pointee.failure = .dtdForbidden
            state.stopParser()
        }
        sax.startElementNs = { raw, local, _, uri, namespaceCount, namespaces, attributeCount, _, attributes in
            guard let raw, let local else { return }
            let state = SAXState.state(raw)
            if state.hot.pointee.depth == 0, let namespaces {
                // two pointers per declaration: the prefix and the URI
                state.rootNamespaces = (0..<Int(namespaceCount)).compactMap { index in
                    namespaces[index * 2 + 1].map { String(cString: $0) }
                }
            }
            state.startElement(
                local: local, uri: uri, attributeCount: Int(attributeCount), attributes: attributes)
        }
        sax.endElementNs = { raw, local, _, uri in
            guard let raw, let local else { return }
            SAXState.state(raw).endElement(local: local, uri: uri)
        }
        sax.characters = { raw, bytes, length in
            guard let raw, let bytes else { return }
            SAXState.state(raw).characters(bytes, count: Int(length))
        }
        sax.ignorableWhitespace = sax.characters
        sax.cdataBlock = sax.characters
        // The parameter is `xmlError *` before libxml2 2.12 and `const xmlError *` after: the closure type
        // is inferred, so one source builds against both.
        sax.serror = { raw, error in
            guard let raw, let error, error.pointee.level.rawValue >= XML_ERR_ERROR.rawValue else { return }
            // A namespace URI that is not a valid absolute URI leaves the document well formed, and Excel
            // writes such URIs itself (Power Pivot, non-ASCII table names).
            if error.pointee.code == XML_WAR_NS_URI.rawValue || error.pointee.code == XML_WAR_NS_URI_RELATIVE.rawValue {
                return
            }
            let state = SAXState.state(raw)
            state.fail(state.position(line: Int(error.pointee.line), column: Int(error.pointee.int2)))
        }
        return sax
    }
}

/// Valid only inside `start(_:)`: the pointers belong to libxml2 (ADR-0003, rule 8). Never store it.
public struct XMLStartElement: ~Copyable {
    fileprivate let state: Unmanaged<SAXState>  // unretained: the element does not outlive the parse
    public let name: XMLNameID?  // nil if not in the vocabulary
    public let namespace: XMLNamespace?
    public let conformance: Conformance?  // of the element's namespace
    public let depth: Int  // root = 0
    /// Attributes in the tag, namespace declarations not counted.
    package let attributeCount: Int
    private let attributes: UnsafeMutablePointer<UnsafePointer<xmlChar>?>?

    fileprivate init(
        state: Unmanaged<SAXState>, name: XMLNameID?, namespace: XMLNamespace?, conformance: Conformance?, depth: Int,
        attributeCount: Int, attributes: UnsafeMutablePointer<UnsafePointer<xmlChar>?>?
    ) {
        self.state = state
        self.name = name
        self.namespace = namespace
        self.conformance = conformance
        self.depth = depth
        self.attributeCount = attributeCount
        self.attributes = attributes
    }

    /// The namespaces the root of the part declares, used or not.
    package var rootNamespaces: [String] { state.takeUnretainedValue().rootNamespaces }

    /// Copies the value. A value that is not UTF-8 gives nil and fails the parse.
    public func attribute(_ name: XMLNameID) -> String? {
        let state = state.takeUnretainedValue()
        guard let attributes,
            let index = state.attributeIndex(name, count: attributeCount, attributes: attributes),
            let begin = attributes[index * 5 + 3], let end = attributes[index * 5 + 4]
        else { return nil }
        return state.decodeAttribute(begin, end)
    }

    /// All attributes in `namespace`, whatever their local names: no vocabulary of names can miss one.
    /// A value that is not UTF-8 fails the parse, as with `attribute(_:)`.
    public func attributes(in namespace: XMLNamespace) -> [(localName: String, value: String)] {
        guard hasPrefixedAttributes, let attributes else { return [] }
        return state.takeUnretainedValue().attributes(in: namespace, count: attributeCount, attributes: attributes)
    }

    /// Every attribute in the order of the tag, of unknown names and namespaces too; namespace declarations are none.
    /// `name` is nil if it is not in the vocabulary, `namespace` is nil for an attribute without a prefix. The value is
    /// decoded; one that is not UTF-8 fails the parse, as with `attribute(_:)`.
    package func forEachAttribute(_ body: (_ name: XMLNameID?, _ namespace: XMLNamespace?, _ value: String) -> Void) {
        guard let attributes else { return }
        state.takeUnretainedValue().forEachAttribute(count: attributeCount, attributes: attributes, body)
    }

    /// As `forEachAttribute`, with names as they are written: no vocabulary of names can miss one. `namespaceURI`
    /// is nil for an attribute without a prefix. Every name and value is copied: not for millions of elements.
    package func forEachNamedAttribute(
        _ body: (_ localName: String, _ namespaceURI: String?, _ value: String) -> Void
    ) {
        guard let attributes else { return }
        state.takeUnretainedValue().forEachNamedAttribute(count: attributeCount, attributes: attributes, body)
    }

    /// Only an attribute with a prefix is in a namespace; most elements, cells among them, have none.
    @inline(__always)
    private var hasPrefixedAttributes: Bool {
        guard let attributes else { return false }
        var index = 0
        while index < attributeCount {
            if attributes[index * 5 + 2] != nil { return true }
            index += 1
        }
        return false
    }

    public func hasAttribute(_ name: XMLNameID) -> Bool {
        guard let attributes else { return false }
        return state.takeUnretainedValue().attributeIndex(name, count: attributeCount, attributes: attributes) != nil
    }

    /// The bytes of a short value as one number, the first byte highest, without a copy: `str` is 0x737472. 0: it is
    /// empty or longer than eight bytes; nil: there is no such attribute.
    package func shortCode(_ name: XMLNameID) -> UInt64? {
        guard let bytes = rawValue(name) else { return nil }
        return bytes.count > 8 ? 0 : bytes.reduce(0) { $0 << 8 | UInt64($1) }
    }

    /// A non-negative whole number, read without a copy of the value.
    package func integer(_ name: XMLNameID) -> XMLAttributeValueOf<Int> {
        guard let bytes = rawValue(name) else { return .absent }
        return XMLNumber.integer(bytes).map { .value($0) } ?? .invalid
    }

    /// A cell address (`B12`), read without a copy of the value.
    package func cellAddress(_ name: XMLNameID) -> XMLAttributeValueOf<XMLCellAddress> {
        guard let bytes = rawValue(name) else { return .absent }
        return XMLCellAddress(bytes).map { .value($0) } ?? .invalid
    }

    /// The value as SAX2 holds it, valid only inside this call of `start(_:)`: references are replaced, but "&"
    /// is still "&#38;" (see `decodeAttribute`), so neither a number nor an address can contain it.
    private func rawValue(_ name: XMLNameID) -> UnsafeBufferPointer<UInt8>? {
        guard let attributes,
            let index = state.takeUnretainedValue().attributeIndex(name, count: attributeCount, attributes: attributes),
            let begin = attributes[index * 5 + 3], let end = attributes[index * 5 + 4]
        else { return nil }
        return UnsafeBufferPointer(start: begin, count: max(end - begin, 0))
    }
}
