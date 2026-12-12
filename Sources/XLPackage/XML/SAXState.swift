import CXML

/// Everything one parse needs inside the C callbacks. Created, used and freed in one task.
final class SAXState {
    private struct Entry {
        let local: UnsafePointer<xmlChar>
        let namespace: XMLNamespace?
        let id: XMLNameID
    }

    var context: xmlParserCtxtPtr?
    private(set) var stopped = false
    private(set) var rootName: XMLName?
    private(set) var rootConformance: Conformance?

    private let handler: any XMLEventHandler
    private let textLimit: Int
    private var failure: PartReadError?

    private var names: [Entry] = []
    private var namespaces: [(uri: UnsafePointer<xmlChar>, namespace: XMLNamespace, conformance: Conformance?)] = []
    private var unknownNamespaces: UInt32 = 0

    private var depth = 0  // of the next element
    private var skipDepth: Int?  // depth of the element whose subtree is skipped
    private var textDepth: Int?  // depth of the element whose text is collected
    private var textName: XMLNameID?
    private var textBytes: [UInt8] = []

    init(handler: any XMLEventHandler, textLimit: Int) {
        self.handler = handler
        self.textLimit = textLimit
    }

    func intern(_ vocabulary: XMLVocabulary, dictionary: xmlDictPtr?) {
        func lookup(_ string: String) -> UnsafePointer<xmlChar>? {
            var bytes = Array(string.utf8)
            bytes.append(0)
            return bytes.withUnsafeBufferPointer { buffer in
                buffer.baseAddress.flatMap { xmlDictLookup(dictionary, $0, -1) }
            }
        }
        for entry in XMLNamespace.known {
            guard let uri = lookup(entry.uri) else { continue }
            namespaces.append((uri, entry.namespace, entry.conformance))
        }
        for name in vocabulary.names {
            if case .other = name.namespace { continue }
            guard let id = vocabulary.id(of: name), let local = lookup(name.localName) else { continue }
            names.append(Entry(local: local, namespace: name.namespace, id: id))
        }
    }

    // MARK: names

    private func namespace(of uri: UnsafePointer<xmlChar>?) -> (XMLNamespace, Conformance?)? {
        guard let uri else { return nil }
        for entry in namespaces where entry.uri == uri {
            return (entry.namespace, entry.conformance)
        }
        // libxml2 interns URIs, so a new pointer is a new URI
        unknownNamespaces += 1
        let namespace = XMLNamespace.other(unknownNamespaces)
        namespaces.append((uri, namespace, nil))
        return (namespace, nil)
    }

    private func id(local: UnsafePointer<xmlChar>, namespace: XMLNamespace?) -> XMLNameID? {
        for entry in names where entry.local == local && entry.namespace == namespace {
            return entry.id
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
    private func drain(_ source: some ByteSource, buffer: inout [UInt8]) throws(PartReadError) {
        var outcome: Result<Void, PartReadError> = .success(())
        buffer.withUnsafeMutableBytes { bytes in
            do throws(PartReadError) {
                while !Task.isCancelled, try source.read(into: bytes) > 0 {}
            } catch {
                outcome = .failure(error)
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
        depth += 1
        guard skipDepth == nil else { return }
        let resolved = namespace(of: uri)
        if current == 0 {
            rootName = XMLName(resolved?.0, String(cString: local))
            rootConformance = resolved?.1
        }
        let element = XMLStartElement(
            state: self, name: id(local: local, namespace: resolved?.0), namespace: resolved?.0,
            conformance: resolved?.1, depth: current, attributeCount: attributeCount, attributes: attributes)
        let name = element.name
        let directive = handler.start(element)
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
        let name = id(local: local, namespace: namespace(of: uri)?.0)
        if textDepth == depth {
            textDepth = nil
            guard let text = String(validating: textBytes, as: UTF8.self) else {
                fail(position())
                stopParser()
                return
            }
            apply(handler.text(text, of: textName, depth: depth))
            if stopped { return }
        }
        apply(handler.end(name, depth: depth))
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
        // five pointers per attribute: localname, prefix, URI, begin and end of the value
        for index in 0..<count {
            guard let local = attributes[index * 5] else { continue }
            let namespace = attributes[index * 5 + 2].flatMap { self.namespace(of: $0)?.0 }
            if self.id(local: local, namespace: namespace) == id { return index }
        }
        return nil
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
            state.failure = .dtdForbidden
            state.stopParser()
        }
        sax.startElementNs = { raw, local, _, uri, _, _, attributeCount, _, attributes in
            guard let raw, let local else { return }
            SAXState.state(raw).startElement(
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
            let state = SAXState.state(raw)
            state.fail(state.position(line: Int(error.pointee.line), column: Int(error.pointee.int2)))
        }
        return sax
    }
}

/// Valid only inside `start(_:)`: the pointers belong to libxml2 (ADR-0003, rule 8). Never store it.
public struct XMLStartElement: ~Copyable {
    fileprivate let state: SAXState
    public let name: XMLNameID?  // nil if not in the vocabulary
    public let namespace: XMLNamespace?
    public let conformance: Conformance?  // of the element's namespace
    public let depth: Int  // root = 0
    private let attributeCount: Int
    private let attributes: UnsafeMutablePointer<UnsafePointer<xmlChar>?>?

    fileprivate init(
        state: SAXState, name: XMLNameID?, namespace: XMLNamespace?, conformance: Conformance?, depth: Int,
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
            let index = state.attributeIndex(name, count: attributeCount, attributes: attributes),
            let begin = attributes[index * 5 + 3], let end = attributes[index * 5 + 4]
        else { return nil }
        return state.decodeAttribute(begin, end)
    }

    public func hasAttribute(_ name: XMLNameID) -> Bool {
        guard let attributes else { return false }
        return state.attributeIndex(name, count: attributeCount, attributes: attributes) != nil
    }
}
