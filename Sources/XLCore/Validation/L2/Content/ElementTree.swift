/// The elements of one stretch, or of a whole element of the first level, with the place of every byte. For the second
/// half of the check: what a changed element was and became.
///
/// libxml2 has read these bytes before, so they are well formed; what this reader does not follow all the same is nil,
/// and nil ends in a refusal. A tree costs 36 bytes for an element besides the text itself.
final class ElementTree: Sendable {
    struct Node: Sendable {
        /// The bytes before "<" that belong to it: what stands between two elements goes with the second one.
        fileprivate(set) var lead: Int32
        fileprivate(set) var start: Int32
        fileprivate(set) var nameEnd: Int32
        /// After the ">" of the start tag.
        fileprivate(set) var openEnd: Int32
        /// The "<" of the end tag; `<a/>` ends where its content does.
        fileprivate(set) var closeStart: Int32
        fileprivate(set) var end: Int32
        /// The first node after this one and all that is inside it.
        fileprivate(set) var next: Int32
        fileprivate(set) var bindings: Int32
    }

    struct Attribute: Sendable {
        let uri: String  // "" is none
        let local: String
        /// As it is written: the prefix, and the value between its quotes.
        let name: ArraySlice<UInt8>
        let raw: ArraySlice<UInt8>
        let value: String
    }

    let bytes: [UInt8]
    let nodes: [Node]
    /// The nodes nothing here contains.
    let tops: [Int]
    /// The prefixes in force, by their number in `Node.bindings`; the first is what the tags around declare.
    private let bindings: [[String: String]]

    /// `around`: the start tags the bytes stand in, the outer one first. `isOpen`: a lone start tag.
    init?(_ bytes: [UInt8], around: [[UInt8]], isOpen: Bool = false) {
        var outer: [String: String] = ["xml": "http://www.w3.org/XML/1998/namespace"]
        for tag in around where !tag.isEmpty {
            guard let declared = Self.declarations(tag[...]) else { return nil }
            outer.merge(declared) { $1 }
        }
        var reader = Reader(bytes: bytes, outer: outer)
        guard bytes.count < Int32.max, reader.read(isOpen: isOpen) else { return nil }
        self.bytes = bytes
        nodes = reader.nodes
        tops = reader.tops
        bindings = reader.bindings
    }

    // MARK: names

    func writtenName(_ node: Int) -> ArraySlice<UInt8> {
        bytes[(Int(nodes[node].start) + 1)..<Int(nodes[node].nameEnd)]
    }

    /// "" is no namespace; nil: a prefix nobody declares.
    func uri(_ node: Int) -> String? {
        let (prefix, _) = Self.split(writtenName(node))
        return self.bindings(of: node)[prefix] ?? (prefix.isEmpty ? "" : nil)
    }

    func local(_ node: Int) -> String { Self.split(writtenName(node)).local }

    func bindings(of node: Int) -> [String: String] { bindings[Int(nodes[node].bindings)] }

    var outerBindings: [String: String] { bindings[0] }

    static func split(_ name: ArraySlice<UInt8>) -> (prefix: String, local: String) {
        guard let colon = name.firstIndex(of: UInt8(ascii: ":")) else {
            return ("", String(decoding: name, as: UTF8.self))
        }
        return (
            String(decoding: name[..<colon], as: UTF8.self), String(decoding: name[(colon + 1)...], as: UTF8.self)
        )
    }

    // MARK: content

    func children(_ node: Int) -> [Int] {
        var children: [Int] = []
        var index = node + 1
        while index < nodes[node].next {
            children.append(index)
            index = Int(nodes[index].next)
        }
        return children
    }

    func hasChildren(_ node: Int) -> Bool { nodes[node].next > node + 1 }

    /// From "<" to the last ">".
    func whole(_ node: Int) -> ArraySlice<UInt8> { bytes[Int(nodes[node].start)..<Int(nodes[node].end)] }
    func startTag(_ node: Int) -> ArraySlice<UInt8> { bytes[Int(nodes[node].start)..<Int(nodes[node].openEnd)] }
    func lead(_ node: Int) -> ArraySlice<UInt8> { bytes[Int(nodes[node].lead)..<Int(nodes[node].start)] }

    /// What stands between the child elements, as it is written: one piece before every child and one after the last.
    func pieces(_ node: Int) -> [ArraySlice<UInt8>] {
        var pieces: [ArraySlice<UInt8>] = []
        var place = Int(nodes[node].openEnd)
        for child in children(node) {
            pieces.append(bytes[place..<Int(nodes[child].start)])
            place = Int(nodes[child].end)
        }
        return pieces + [bytes[place..<Int(nodes[node].closeStart)]]
    }

    /// The text of the element without that of its children; nil: a reference we do not know.
    func text(_ node: Int) -> String? {
        var text: [UInt8] = []
        for piece in pieces(node) {
            guard XMLText.append(piece, to: &text) else { return nil }
        }
        return String(decoding: text, as: UTF8.self)
    }

    /// Both without the declarations of prefixes, in the order they are written; nil: not understood.
    func attributes(_ node: Int) -> [Attribute]? {
        let known = bindings(of: node)
        guard let written = Self.written(startTag(node)) else { return nil }
        var attributes: [Attribute] = []
        for (name, raw) in written where !Self.isDeclaration(name) {
            let (prefix, local) = Self.split(name)
            guard let uri = prefix.isEmpty ? "" : known[prefix], let value = XMLText.attribute(raw) else { return nil }
            attributes.append(Attribute(uri: uri, local: local, name: name, raw: raw, value: value))
        }
        return attributes
    }

    func attribute(_ node: Int, _ local: String, uri: String = "") -> String? {
        attributes(node)?.first { $0.local == local && $0.uri == uri }?.value
    }

    func declarations(_ node: Int) -> [String: String]? { Self.declarations(startTag(node)) }

    private static func isDeclaration(_ name: ArraySlice<UInt8>) -> Bool {
        name.elementsEqual("xmlns".utf8) || name.starts(with: "xmlns:".utf8)
    }

    private static func declarations(_ tag: ArraySlice<UInt8>) -> [String: String]? {
        guard let written = written(tag) else { return nil }
        var declared: [String: String] = [:]
        for (name, raw) in written where isDeclaration(name) {
            guard let uri = XMLText.attribute(raw) else { return nil }
            declared[name.count == 5 ? "" : String(decoding: name.dropFirst(6), as: UTF8.self)] = uri
        }
        return declared
    }

    /// The attributes of a start tag as they are written; bytes before its "<" are passed over.
    private static func written(_ tag: ArraySlice<UInt8>) -> [(name: ArraySlice<UInt8>, raw: ArraySlice<UInt8>)]? {
        guard let start = tagStart(tag) else { return nil }
        var index = start + 1
        let end = tag.endIndex
        func isEnd(_ byte: UInt8) -> Bool { byte == 0x3E || byte == 0x2F }
        while index < end, !XMLText.isBlank(tag[index]), !isEnd(tag[index]) { index += 1 }
        var attributes: [(name: ArraySlice<UInt8>, raw: ArraySlice<UInt8>)] = []
        while true {
            while index < end, XMLText.isBlank(tag[index]) { index += 1 }
            guard index < end else { return nil }
            if isEnd(tag[index]) { return attributes }
            let name = index
            while index < end, tag[index] != 0x3D, !XMLText.isBlank(tag[index]) { index += 1 }
            let nameEnd = index
            while index < end, tag[index] != 0x22, tag[index] != 0x27 { index += 1 }
            guard index < end, let close = tag[(index + 1)...].firstIndex(of: tag[index]) else { return nil }
            attributes.append((tag[name..<nameEnd], tag[(index + 1)..<close]))
            index = close + 1
        }
    }

    /// Past comments and the like.
    private static func tagStart(_ bytes: ArraySlice<UInt8>) -> Int? {
        var index = bytes.startIndex
        while let start = bytes[index...].firstIndex(of: 0x3C) {
            guard let end = XMLText.endOfMarkup(bytes, start) else { return start }
            index = end
        }
        return nil
    }

    private struct Reader {
        let bytes: [UInt8]
        var nodes: [Node] = []
        var tops: [Int] = []
        var bindings: [[String: String]]

        init(bytes: [UInt8], outer: [String: String]) {
            self.bytes = bytes
            bindings = [outer]
        }

        mutating func read(isOpen: Bool) -> Bool {
            var open: [Int] = []
            var (index, lead) = (0, 0)
            while let start = bytes[index...].firstIndex(of: 0x3C) {
                if let end = XMLText.endOfMarkup(bytes[...], start) {
                    index = end
                    continue
                }
                guard start + 1 < bytes.count else { return false }
                if bytes[start + 1] == 0x2F {
                    guard let node = open.popLast(), let close = bytes[start...].firstIndex(of: 0x3E) else {
                        return false
                    }
                    nodes[node].closeStart = Int32(start)
                    nodes[node].end = Int32(close + 1)
                    nodes[node].next = Int32(nodes.count)
                    index = close + 1
                } else {
                    guard let close = Self.tagEnd(bytes, start) else { return false }
                    var nameEnd = start + 1
                    while nameEnd < close, !XMLText.isBlank(bytes[nameEnd]), bytes[nameEnd] != 0x2F { nameEnd += 1 }
                    guard nameEnd > start + 1 else { return false }
                    let parent = open.last
                    if parent == nil { tops.append(nodes.count) }
                    var binding = parent.map { Int(nodes[$0].bindings) } ?? 0
                    let tag = bytes[start...close]
                    // most tags declare nothing, and the word is seldom anywhere else
                    if tag.count > 8, Self.contains(tag, "xmlns") {
                        guard let declared = ElementTree.declarations(tag) else { return false }
                        if !declared.isEmpty {
                            bindings.append(bindings[binding].merging(declared) { $1 })
                            binding = bindings.count - 1
                        }
                    }
                    let isWhole = bytes[close - 1] == 0x2F
                    nodes.append(
                        Node(
                            lead: Int32(lead), start: Int32(start), nameEnd: Int32(nameEnd), openEnd: Int32(close + 1),
                            closeStart: Int32(close + 1), end: Int32(close + 1), next: Int32(nodes.count + 1),
                            bindings: Int32(binding)))
                    if !isWhole { open.append(nodes.count - 1) }
                    index = close + 1
                }
                lead = index
            }
            if isOpen { return nodes.count == 1 && index == bytes.count }
            return open.isEmpty && index == bytes.count
        }

        /// The ">" of the start tag, not one inside a value.
        static func tagEnd(_ bytes: [UInt8], _ start: Int) -> Int? {
            var quote: UInt8 = 0
            var index = start + 1
            while index < bytes.count {
                let byte = bytes[index]
                if quote != 0 {
                    if byte == quote { quote = 0 }
                } else if byte == 0x22 || byte == 0x27 {
                    quote = byte
                } else if byte == 0x3E {
                    return index
                }
                index += 1
            }
            return nil
        }

        static func contains(_ bytes: ArraySlice<UInt8>, _ word: StaticString) -> Bool {
            word.withUTF8Buffer { word in
                guard bytes.count >= word.count else { return false }
                return bytes.indices.dropLast(word.count - 1).contains {
                    bytes[$0] == word[0] && bytes[$0...].starts(with: word)
                }
            }
        }
    }
}

/// The characters behind the bytes of an XML part.
enum XMLText {
    static func isBlank(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09 }

    /// If `<!--`, `<![CDATA[` or `<?` starts here, where it ends; nil: something else, or no end.
    static func endOfMarkup(_ bytes: ArraySlice<UInt8>, _ start: Int) -> Int? {
        let rest = bytes[start...]
        let (opening, closing): (StaticString, StaticString)
        guard rest.count > 1 else { return nil }
        switch rest[start + 1] {
        case 0x3F: (opening, closing) = ("<?", "?>")
        case 0x21 where rest.starts(with: "<!--".utf8): (opening, closing) = ("<!--", "-->")
        case 0x21 where rest.starts(with: "<![CDATA[".utf8): (opening, closing) = ("<![CDATA[", "]]>")
        default: return nil
        }
        var index = start + opening.utf8CodeUnitCount
        let last = closing.utf8CodeUnitCount
        return closing.withUTF8Buffer { closing in
            while index + last <= bytes.endIndex {
                if bytes[index] == closing[0], bytes[index...].starts(with: closing) { return index + last }
                index += 1
            }
            return nil
        }
    }

    /// The text of what stands between two tags. False: a reference that is neither predefined nor a character.
    static func append(_ raw: ArraySlice<UInt8>, to text: inout [UInt8]) -> Bool {
        var index = raw.startIndex
        while index < raw.endIndex {
            switch raw[index] {
            case 0x3C:
                guard let end = endOfMarkup(raw, index) else { return false }
                if raw[index + 1] == 0x21, raw[index + 2] == 0x5B {
                    appendLines(raw[(index + 9)..<(end - 3)], to: &text)
                }
                index = end
            case 0x26:
                guard let end = appendReference(raw, index, to: &text) else { return false }
                index = end
            default:
                let end = raw[index...].firstIndex { $0 == 0x3C || $0 == 0x26 } ?? raw.endIndex
                appendLines(raw[index..<end], to: &text)
                index = end
            }
        }
        return true
    }

    static func attribute(_ raw: ArraySlice<UInt8>) -> String? {
        guard raw.contains(where: { $0 == 0x26 || $0 < 0x20 }) else { return String(decoding: raw, as: UTF8.self) }
        var text: [UInt8] = []
        var index = raw.startIndex
        while index < raw.endIndex {
            switch raw[index] {
            case 0x26:
                guard let end = appendReference(raw, index, to: &text) else { return nil }
                index = end
                continue
            case 0x0D where index + 1 < raw.endIndex && raw[index + 1] == 0x0A: break  // the next one counts
            case 0x09, 0x0A, 0x0D: text.append(0x20)
            case let byte: text.append(byte)
            }
            index += 1
        }
        return String(decoding: text, as: UTF8.self)
    }

    /// CR LF and CR are LF to a reader of XML.
    private static func appendLines(_ raw: ArraySlice<UInt8>, to text: inout [UInt8]) {
        guard raw.contains(0x0D) else {
            text += raw
            return
        }
        for index in raw.indices {
            if raw[index] != 0x0D {
                text.append(raw[index])
            } else if index + 1 == raw.endIndex || raw[index + 1] != 0x0A {
                text.append(0x0A)
            }
        }
    }

    /// After the ";".
    private static func appendReference(_ raw: ArraySlice<UInt8>, _ start: Int, to text: inout [UInt8]) -> Int? {
        guard let end = raw[start...].prefix(16).firstIndex(of: 0x3B) else { return nil }
        let name = String(decoding: raw[(start + 1)..<end], as: UTF8.self)
        switch name {
        case "lt": text.append(0x3C)
        case "gt": text.append(0x3E)
        case "amp": text.append(0x26)
        case "quot": text.append(0x22)
        case "apos": text.append(0x27)
        default:
            guard name.hasPrefix("#") else { return nil }
            let digits = name.dropFirst()
            let number = digits.hasPrefix("x") ? UInt32(digits.dropFirst(), radix: 16) : UInt32(digits)
            guard let number, let scalar = Unicode.Scalar(number) else { return nil }
            text += Array(String(Character(scalar)).utf8)
        }
        return end + 1
    }
}
