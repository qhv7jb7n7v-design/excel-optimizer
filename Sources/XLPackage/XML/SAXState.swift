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

    var context: xmlParserCtxtPtr?
    var stopsOnCancellation = true
    @exclusivity(unchecked) private(set) var stopped = false
    private(set) var rootName: XMLName?
    private(set) var rootConformance: Conformance?

    /// The handler's methods bound to its concrete type: calling through `any XMLEventHandler` on every
    /// element is measurably slower.
    private let onStart: (borrowing XMLStartElement) -> XMLDirective
    private let onEnd: (XMLNameID?, Int) -> XMLDirective
    private let onText: (String, XMLNameID?, Int) -> XMLDirective
    private let textLimit: Int
    private let depthLimit: Int
    private let unknownNamespaceLimit: Int
    @exclusivity(unchecked) private var failure: PartReadError?

    // Looked up for every element and attribute: the dynamic exclusivity checks are switched off. One task
    // drives the parser, and no handler can re-enter it while a table is being changed.
    @exclusivity(unchecked) private var names: [Entry] = []
    @exclusivity(unchecked) private var namesByID: [Entry?] = []
    @exclusivity(unchecked) private var namespaces: [Namespace] = []
    // Index in `namespaces` of every URI that is not known, after the known ones.
    private var unknownNamespaces: [UnsafePointer<xmlChar>: Int] = [:]
    private var knownCount = 0

    @exclusivity(unchecked) private var depth = 0  // of the next element
    @exclusivity(unchecked) private var skipDepth: Int?  // depth of the element whose subtree is skipped
    @exclusivity(unchecked) private var textDepth: Int?  // depth of the element whose text is collected
    private var textName: XMLNameID?
    private var textBytes: [UInt8] = []

    init<Handler: XMLEventHandler>(handler: Handler, limits: ReadLimits) {
        onStart = { element in handler.start(element) }
        onEnd = { name, depth in handler.end(name, depth: depth) }
        onText = { value, name, depth in handler.text(value, of: name, depth: depth) }
        textLimit = limits.maxTextAccumulationBytes
        depthLimit = limits.maxXMLDepth
        unknownNamespaceLimit = limits.maxUnknownNamespaces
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
            namespaces.append(
                Namespace(uri: uri, code: code, namespace: entry.namespace, conformance: entry.conformance))
        }
        knownCount = namespaces.count
        namesByID = [Entry?](repeating: nil, count: vocabulary.names.count)
        for name in vocabulary.names {
            // unknown namespaces have no code here, so their names never match
            let code: Int? = name.namespace.map { codes[$0] } ?? Self.noNamespace
            guard let code, let id = vocabulary.id(of: name), let local = lookup(name.localName) else { continue }
            let entry = Entry(local: local, code: code, id: id)
            names.append(entry)
            namesByID[Int(id.rawValue)] = entry
        }
    }

    // MARK: names

    /// Index in `namespaces`, nil for no namespace.
    private func namespaceIndex(of uri: UnsafePointer<xmlChar>?) -> Int? {
        guard let uri else { return nil }
        var index = 0
        while index < knownCount {
            if namespaces[index].uri == uri { return index }
            index += 1
        }
        // libxml2 interns URIs, so a new pointer is a new URI
        if let found = unknownNamespaces[uri] { return found }
        let number = UInt32(truncatingIfNeeded: unknownNamespaces.count + 1)
        namespaces.append(Namespace(uri: uri, code: -1 - Int(number), namespace: .other(number), conformance: nil))
        unknownNamespaces[uri] = namespaces.count - 1
        // Past the limit the URI still gets its own entry, so that it cannot pass for "no namespace".
        if unknownNamespaces.count > unknownNamespaceLimit {
            fail(.limitExceeded(.namespaces))
            stopParser()
        }
        return namespaces.count - 1
    }

    private func id(local: UnsafePointer<xmlChar>, code: Int) -> XMLNameID? {
        var index = 0
        while index < names.count {
            if names[index].local == local, names[index].code == code { return names[index].id }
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
        if failure == nil { failure = error }
    }

    private func stopParser() {
        if let context { xmlStopParser(context) }
    }

    /// Order of ADR-0003, rule 7: our own reasons, then the source, then libxml2.
    func check(status: Int32, source: some ByteSource, buffer: inout [UInt8]) throws(PartReadError) {
        if let failure {
            if case .xml = failure { try drain(source, buffer: &buffer) }
            throw failure
        }
        if stopped { return }
        if status != 0 {
            let error = position()
            try drain(source, buffer: &buffer)
            throw error
        }
    }

    /// Damaged data often breaks the XML before the part ends. Reading on finds the real reason (CRC).
    /// The end of a prefix is not such a reason: it is our own cut, and the XML error stands.
    private func drain(_ source: some ByteSource, buffer: inout [UInt8]) throws(PartReadError) {
        var outcome: Result<Void, PartReadError> = .success(())
        buffer.withUnsafeMutableBytes { bytes in
            do throws(PartReadError) {
                while !(stopsOnCancellation && Task.isCancelled), try source.read(into: bytes) > 0 {}
            } catch {
                if error != .limitExceeded(.prefix) { outcome = .failure(error) }
            }
        }
        try outcome.get()
    }

    // MARK: events

    private var ignoresEvents: Bool { stopped || failure != nil }

    private func apply(_ directive: XMLDirective) {
        if directive == .stop {
            stopped = true
            stopParser()
        }
    }

    private func startElement(
        local: UnsafePointer<xmlChar>, uri: UnsafePointer<xmlChar>?, attributeCount: Int,
        attributes: UnsafeMutablePointer<UnsafePointer<xmlChar>?>?
    ) {
        guard !ignoresEvents else { return }
        let current = depth
        guard current < depthLimit else {
            fail(.limitExceeded(.depth))
            stopParser()
            return
        }
        depth += 1
        guard skipDepth == nil else { return }
        let found = namespaceIndex(of: uri).map { namespaces[$0] }
        guard failure == nil else { return }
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
        case .skipChildren: skipDepth = current
        case .collectText:
            if textDepth == nil {
                textDepth = current
                textName = name
                textBytes.removeAll(keepingCapacity: true)
            }
        case .stop: apply(directive)
        }
    }

    private func endElement(local: UnsafePointer<xmlChar>, uri: UnsafePointer<xmlChar>?) {
        guard !ignoresEvents else { return }
        depth -= 1
        if let skipped = skipDepth {
            guard depth == skipped else { return }
            skipDepth = nil
        }
        let code = namespaceIndex(of: uri).map { namespaces[$0].code } ?? Self.noNamespace
        guard failure == nil else { return }
        let name = id(local: local, code: code)
        if textDepth == depth {
            textDepth = nil
            guard let text = String(validating: textBytes, as: UTF8.self) else {
                fail(position())
                stopParser()
                return
            }
            apply(onText(text, textName, depth))
            if stopped { return }
        }
        apply(onEnd(name, depth))
    }

    private func characters(_ bytes: UnsafePointer<xmlChar>, count: Int) {
        guard !ignoresEvents, textDepth != nil, skipDepth == nil, count > 0 else { return }
        guard count <= textLimit - textBytes.count else {
            fail(.limitExceeded(.text))
            stopParser()
            return
        }
        textBytes.append(contentsOf: UnsafeBufferPointer(start: bytes, count: count))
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
        guard position >= 0, position < namesByID.count, let wanted = namesByID[position] else { return nil }
        // five pointers per attribute: localname, prefix, URI, begin and end of the value
        var index = 0
        while index < count {
            if attributes[index * 5] == wanted.local {
                let code =
                    namespaceIndex(of: attributes[index * 5 + 2]).map { namespaces[$0].code } ?? Self.noNamespace
                if code == wanted.code { return index }
            }
            index += 1
        }
        return nil
    }

    // MARK: libxml2

    private static func state(_ raw: UnsafeMutableRawPointer) -> SAXState {
        Unmanaged<SAXState>.fromOpaque(raw).takeUnretainedValue()
    }

    /// For the per-element callbacks: no retain and release. `parse` keeps the state alive.
    private static func withState(_ raw: UnsafeMutableRawPointer, _ body: (SAXState) -> Void) {
        Unmanaged<SAXState>.fromOpaque(raw)._withUnsafeGuaranteedRef(body)
    }

    static func callbacks() -> xmlSAXHandler {
        var sax = xmlSAXHandler()
        sax.initialized = UInt32(XML_SAX2_MAGIC)
        // DTD is refused as a whole, before any declaration is read (ADR-0003, rule 3).
        sax.internalSubset = { raw, _, _, _ in
            guard let raw else { return }
            let state = SAXState.state(raw)
            state.failure = .dtdForbidden
            state.stopParser()
        }
        sax.startElementNs = { raw, local, _, uri, _, _, attributeCount, _, attributes in
            guard let raw, let local else { return }
            SAXState.withState(raw) {
                $0.startElement(local: local, uri: uri, attributeCount: Int(attributeCount), attributes: attributes)
            }
        }
        sax.endElementNs = { raw, local, _, uri in
            guard let raw, let local else { return }
            SAXState.withState(raw) { $0.endElement(local: local, uri: uri) }
        }
        sax.characters = { raw, bytes, length in
            guard let raw, let bytes else { return }
            SAXState.withState(raw) { $0.characters(bytes, count: Int(length)) }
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
    private let attributeCount: Int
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

    /// Copies the value. A value that is not UTF-8 gives nil and fails the parse.
    public func attribute(_ name: XMLNameID) -> String? {
        guard let attributes,
            let index = state._withUnsafeGuaranteedRef({
                $0.attributeIndex(name, count: attributeCount, attributes: attributes)
            }),
            let begin = attributes[index * 5 + 3], let end = attributes[index * 5 + 4]
        else { return nil }
        return state.takeUnretainedValue().decodeAttribute(begin, end)
    }

    public func hasAttribute(_ name: XMLNameID) -> Bool {
        guard let attributes else { return false }
        return state._withUnsafeGuaranteedRef {
            $0.attributeIndex(name, count: attributeCount, attributes: attributes) != nil
        }
    }
}
