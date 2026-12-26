// What a module asks to change in the content of a workbook (ADR-0015): places and new texts, never byte offsets.
// The set of operations is closed. Not Codable: it holds texts of the workbook.

/// One cell of a sheet, both numbers from 1.
public struct CellAddress: Sendable, Hashable, Comparable, CustomStringConvertible {
    // A workbook may have half a million edits.
    private let storedRow, storedColumn: Int32

    public var row: Int { Int(storedRow) }
    public var column: Int { Int(storedColumn) }

    /// nil: off the sheet.
    public init?(row: Int, column: Int) {
        guard 1...XMLCellAddress.maxRow ~= row, 1...XMLCellAddress.maxColumn ~= column else { return nil }
        storedRow = Int32(row)
        storedColumn = Int32(column)
    }

    /// "B12".
    public var description: String {
        var letters = ""
        var rest = column
        while rest > 0 {
            let letter = Character(UnicodeScalar(UInt8(ascii: "A") + UInt8((rest - 1) % 26)))
            letters.insert(letter, at: letters.startIndex)
            rest = (rest - 1) / 26
        }
        return letters + String(row)
    }

    public static func < (lhs: CellAddress, rhs: CellAddress) -> Bool {
        (lhs.storedRow, lhs.storedColumn) < (rhs.storedRow, rhs.storedColumn)
    }
}

public enum CellField: UInt8, Sendable, Hashable, CaseIterable {
    case formula  // the `f` element
    case value  // the `v` element
    case type  // the `t` attribute of `c`
    case content  // everything in the cell and its type; the address and the style stay
}

/// One step from an element to a child of it.
public struct NodeStep: Sendable, Hashable {
    /// Without the prefix. A guard: the edit is refused when the element at `index` has another name.
    public let name: String
    /// From 0, among all child elements of the parent, whatever their names.
    public let index: Int

    public init(_ name: String, _ index: Int) {
        self.name = name
        self.index = index
    }
}

/// Always a place of the source, also when another edit of the same part removes something before it.
public enum ContentSite: Sendable, Hashable {
    case cell(CellAddress, CellField)
    /// The steps after the root element; empty is the root itself.
    case node([NodeStep])
}

/// Which operation goes with which site:
/// - `.cell(_, .formula)`: `setFormula`, `setArrayFormula`, `setText`, `remove`;
/// - `.cell(_, .value)`, `.cell(_, .type)`: `setText`, `remove`;
/// - `.cell(_, .content)`: `setInlineString`, `remove`;
/// - `.node`: `setText`, `setAttribute`, `remove`, `reorder`, `insert`, `setNamespace`.
///
/// All texts are plain; the core escapes them.
public enum ContentOperation: Sendable, Hashable {
    /// The whole `f` becomes an ordinary formula without attributes: how a shared group is written out.
    case setFormula(String)
    /// The whole `f` becomes an array formula of this one cell: `t="array"` and `ref`.
    case setArrayFormula(String)
    /// New text of the element, or a new value of the type; the attributes of the element stay.
    case setText(String)
    /// The cell holds this text itself (`t="inlineStr"`). A cell that the sheet does not have is added.
    case setInlineString(String)
    /// nil removes the attribute.
    case setAttribute(XMLName, String?)
    case remove
    /// All child elements in their new order, each by its old index. Their bytes are moved, not rewritten.
    case reorder([Int])
    /// A new child element before the one of this index; the number of the children puts it last.
    indirect case insert(SmallElement, before: Int)
    /// The element alone goes to this namespace, by its URI; what is inside it stays in its own. A prefix for it must
    /// be in force there.
    case setNamespace(String)
}

/// An element to add: a relationship, a defined name, a font.
public struct SmallElement: Sendable, Hashable {
    public static let maximumElements = 16

    public struct Attribute: Sendable, Hashable {
        public let name: XMLName
        public let value: String

        public init(_ name: XMLName, _ value: String) {
            self.name = name
            self.value = value
        }
    }

    public let name: XMLName
    /// In the order they are written.
    public let attributes: [Attribute]
    public let text: String
    public let children: [SmallElement]
    /// Of the whole tree, this one included.
    public let elementCount: Int

    /// nil: more than `maximumElements`, two equal attributes, or both a text and children.
    public init?(_ name: XMLName, _ attributes: [Attribute] = [], text: String = "", children: [SmallElement] = []) {
        let count = children.reduce(1) { $0 + $1.elementCount }
        guard count <= Self.maximumElements, Set(attributes.map(\.name)).count == attributes.count,
            text.isEmpty || children.isEmpty
        else { return nil }
        self.name = name
        self.attributes = attributes
        self.text = text
        self.children = children
        elementCount = count
    }
}

public struct ContentEdit: Sendable, Hashable {
    /// Half a million edits is the limit of one workbook; past it nothing is offered.
    public static let maximumCount = 500_000

    public let part: PartName
    public let site: ContentSite
    public let operation: ContentOperation

    public init(part: PartName, site: ContentSite, operation: ContentOperation) {
        self.part = part
        self.site = site
        self.operation = operation
    }
}
