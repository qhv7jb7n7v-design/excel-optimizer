import XLCore
import XLPackage

/// The names one pass knows, as short keys: `cfRule` is of the main namespace, `x14:cfRule` of a prefix below,
/// `@dxfId` an attribute.
struct RepairNames: Sendable {
    private static let prefixes: [Substring: XMLNamespace] = [
        "x14": .spreadsheetML2009, "mc": .markupCompatibility, "a": .drawingML, "xdr": .spreadsheetDrawing,
        "r": .officeRelationships, "rel": .packageRelationships, "ct": .contentTypes,
    ]

    let vocabulary: XMLVocabulary
    private let keys: [String]
    private let locals: [String]
    private let ids: [String: XMLNameID]

    init(_ keys: [String]) {
        let names = keys.map { key -> XMLName in
            let isAttribute = key.hasPrefix("@")
            let parts = key.drop { $0 == "@" }.split(separator: ":", maxSplits: 1)
            if parts.count == 2 { return XMLName(Self.prefixes[parts[0]], String(parts[1])) }
            return XMLName(isAttribute ? nil : .spreadsheetML, String(parts.first ?? ""))
        }
        vocabulary = XMLVocabulary(names)
        self.keys = keys
        locals = names.map(\.localName)
        var ids: [String: XMLNameID] = [:]
        for (key, name) in zip(keys, names) { ids[key] = vocabulary.id(of: name) }
        self.ids = ids
    }

    func id(_ key: String) -> XMLNameID? { ids[key] }
    func key(_ id: XMLNameID?) -> String? { id.map { keys[Int($0.rawValue)] } }
    fileprivate func local(_ id: XMLNameID) -> String { locals[Int(id.rawValue)] }
}

/// A reading that knows where it is: the way from the root to the open element, by numbers among all children. The
/// places of a repair are made of it.
class RepairPass: XMLEventHandler {
    private struct Open {
        let name: XMLNameID?
        /// Among all children of its parent.
        let index: Int
        var children = 0
    }

    let names: RepairNames
    private var open: [Open] = []

    init(_ names: RepairNames) {
        self.names = names
    }

    // MARK: for the passes

    /// The element is on the way already. `key` is empty for a name the pass does not know.
    func opened(_ element: borrowing XMLStartElement, _ key: String) -> XMLDirective { .proceed }
    /// The element is still on the way.
    func closed(_ key: String, depth: Int) {}
    /// The whole text of an element that was opened with `.collectText`, before it is closed.
    func read(_ text: String, _ key: String, depth: Int) {}

    /// Of the open element.
    var index: Int { open.last?.index ?? 0 }
    var childCount: Int { open.last?.children ?? 0 }

    /// The key of the open element this deep; empty: not known, or nothing is open there.
    func key(at depth: Int) -> String {
        open.indices.contains(depth) ? names.key(open[depth].name) ?? "" : ""
    }

    /// The element open at this depth, or the innermost one. nil: an element on the way has a name the pass does not
    /// know, and an edit has to name it.
    func site(at depth: Int? = nil) -> [NodeStep]? {
        // a root of another namespace is another document, whatever stands in it
        if let root = open.first, root.name == nil { return nil }
        var steps: [NodeStep] = []
        for element in open.prefix((depth ?? open.count - 1) + 1).dropFirst() {
            guard let name = element.name else { return nil }
            steps.append(NodeStep(names.local(name), element.index))
        }
        return steps
    }

    // MARK: events

    final func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        let parent = open.count - 1
        open.append(Open(name: element.name, index: parent < 0 ? 0 : open[parent].children))
        if parent >= 0 { open[parent].children += 1 }
        return opened(element, names.key(element.name) ?? "")
    }

    final func end(_ name: XMLNameID?, depth: Int) -> XMLDirective {
        closed(names.key(name) ?? "", depth: depth)
        open.removeLast()
        return .proceed
    }

    final func text(_ value: String, of name: XMLNameID?, depth: Int) -> XMLDirective {
        read(value, names.key(name) ?? "", depth: depth)
        return .proceed
    }

    var takesTextPieces: Bool { false }
    func textPiece(_ bytes: UnsafeBufferPointer<UInt8>) {}
}

/// The right order of the children of an element.
struct RepairOrder {
    private let ranks: [String: Int]
    private var children: [Int?] = []

    /// - Parameter names: keys, in the order of the schema.
    init(_ names: [String]) {
        ranks = Dictionary(names.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
    }

    mutating func add(_ key: String) { children.append(ranks[key]) }

    /// nil: they are in order. A child of another name stays behind the one before it.
    var sorted: [Int]? { Self.sorted(children) }

    static func sorted(_ ranks: [Int?]) -> [Int]? {
        var last = -1
        let full = ranks.map { rank -> Int in
            if let rank { last = rank }
            return last
        }
        let order = full.indices.sorted { (full[$0], $0) < (full[$1], $1) }
        return order.elementsEqual(full.indices) ? nil : order
    }
}
