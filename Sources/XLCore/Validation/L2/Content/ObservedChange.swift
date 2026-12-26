import XLPackage

/// One thing the copy says otherwise than the source: an attribute, a text, a cell, an element that is gone or new
/// (design 7.1, section 4, step 4). Found without the plan; the list of the person is compared with it later.
///
/// The changes of one part together say all of its difference: made in the source, they give the copy, but for blanks
/// around elements that moved. Another list may say the same: of equal elements side by side the first count as kept, and
/// a child that was replaced by one of the same name counts as changed.
struct ObservedChange: Sendable {
    enum What: Sendable {
        /// Not a declaration of a prefix. nil: there is none.
        case attribute(ObservedName, old: String?, new: String?)
        /// Of an element, without the text of its children.
        case text(old: String, new: String)
        /// The element has the same local name in another namespace. Nothing is said about its descendants: each that
        /// went too is a change of its own.
        case namespace(old: String, new: String)
        case removed(ObservedElement)
        /// A new child: before one of these children of the source, all of which say the same; their number is "last".
        /// Several at one place come in their order.
        case inserted(ObservedElement, before: ClosedRange<Int>)
        /// The children the two versions share stand in another order: the old indexes as the copy has them.
        case reordered([Int])
        /// Cells are told by their address, whatever else in the row has changed.
        case cell(CellAddress, CellChange)
        /// The sheet had no such row. Its cells follow, each as a change of its own. `isPlain`: it stands in its order
        /// and has nothing but its number and cells.
        case row(Int, isPlain: Bool)
        /// Other prefixes are declared. No name in here can be trusted to mean what it did.
        case declarations
        /// Other bytes that say the same: a comment, another quote, blanks between elements that did not move; and
        /// whatever stands outside of the root element.
        case markup
    }

    /// The steps from the root to the element; to the parent of an `inserted` or `reordered` one, of a new row and
    /// its cells; to the row of any other cell. As in `ContentSite`, places of the source.
    let path: [NodeStep]
    let what: What
}

struct ObservedName: Sendable, Hashable {
    /// "" is none.
    let uri: String
    let local: String

    /// A namespace that `XMLNamespace` does not know matches nothing.
    func isName(_ name: XMLName) -> Bool {
        guard local.utf8.elementsEqual(name.localName.utf8) else { return false }
        guard let namespace = name.namespace else { return uri.isEmpty }
        if case .other = namespace { return false }
        return XMLNamespace.resolve(uri).0 == namespace
    }
}

/// An element of either version, all of it. It keeps the bytes of its stretch in memory.
struct ObservedElement: Sendable {
    let tree: ElementTree
    let node: Int

    var name: String { tree.local(node) }
    var uri: String { tree.uri(node) ?? "" }
    var text: String { tree.text(node) ?? "" }
    var children: [ObservedElement] { tree.children(node).map { ObservedElement(tree: tree, node: $0) } }
    var bytes: ArraySlice<UInt8> { tree.whole(node) }
    /// This one and all inside it.
    var count: Int { Int(tree.nodes[node].next) - node }

    func attribute(_ local: String, uri: String = "") -> String? { tree.attribute(node, local, uri: uri) }
    var attributes: [(name: ObservedName, value: String)] {
        (tree.attributes(node) ?? []).map { (ObservedName(uri: $0.uri, local: $0.local), $0.value) }
    }

    func isNamed(_ namespace: XMLNamespace, _ local: String) -> Bool {
        name == local && XMLNamespace.resolve(uri).0 == namespace
    }
}

/// What a cell was and is; nil: it was not there.
struct CellChange: Sendable {
    let old: ObservedCell?
    let new: ObservedCell?
    /// Something besides the formula, the value, the text and the type: the style, an element we do not know, a prefix,
    /// a place out of order. No edit of a cell does that.
    let isMore: Bool
}

struct ObservedCell: Sendable {
    struct Formula: Sendable {
        let text: String
        /// `t`, `si`, `ref` and the like.
        let attributes: [String: String]
    }

    /// The `t` as it is written; nil means a number.
    let type: String?
    let formula: Formula?
    let value: String?
    /// `is`: the text in the cell itself.
    let inline: ObservedElement?
    let element: ObservedElement
}

/// The order of the bytes and not of the characters: Swift takes "é" and "e\u{301}" for one string, Excel does not.
func isSameText(_ a: String?, _ b: String?) -> Bool {
    guard let a, let b else { return a == nil && b == nil }
    return a.utf8.elementsEqual(b.utf8)
}
