// What an opportunity changes in the package, semantically (ADR-0010 §2). No byte offsets: `XMLSplice`
// finds them at dry-run and at write time. The set of actions and selectors is closed: a new one needs an ADR.

/// The changes of one opportunity, at most one entry per part and sorted by part.
public struct ChangeSet: Codable, Sendable, Hashable {
    public let changes: [PartChange]
    /// Derived, never declared by a module: `.full` once a part outside the OPC metadata is edited.
    public let scope: WriteScope
    /// A change the Planner turns into parts once the selection is known (ADR-0013).
    public let book: BookChange?
    /// The same for the styles (ADR-0014).
    public let styles: StyleChange?

    public init(_ changes: [PartChange], book: BookChange? = nil, styles: StyleChange? = nil) {
        self.changes = changes.sorted { $0.part < $1.part }
        self.book = book
        self.styles = styles
        scope = book == nil && styles == nil ? Self.scope(of: changes) : .full
    }

    public var isEmpty: Bool { changes.isEmpty && book == nil && styles == nil }

    /// `.rels` and `[Content_Types].xml` are package metadata; deleting or recompressing a part does not
    /// touch content. Anything else edited (a sheet's `pageSetup`) is a content change.
    static func scope(of changes: [PartChange]) -> WriteScope {
        for change in changes {
            switch change.action {
            case .delete, .recompressIfSmaller: continue
            case .editSheet, .editFormulas, .editStyles: return .full
            case .edit(let edits):
                if !change.part.isPackageMetadata { return .full }
                if edits.contains(where: { if case .pageSetup = $0.selector { true } else { false } }) { return .full }
            }
        }
        return .packageOnly
    }

    private enum CodingKeys: String, CodingKey { case changes, scope, book, styles }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            try container.decode([PartChange].self, forKey: .changes),
            book: try container.decodeIfPresent(BookChange.self, forKey: .book),
            styles: try container.decodeIfPresent(StyleChange.self, forKey: .styles))
        let declared = try container.decode(WriteScope.self, forKey: .scope)
        guard declared == scope else {
            throw DecodingError.dataCorruptedError(
                forKey: .scope, in: container, debugDescription: "scope \(declared) differs from \(scope)")
        }
    }
}

public struct PartChange: Codable, Sendable, Hashable {
    public let part: PartName
    public let action: PartAction

    public init(part: PartName, action: PartAction) {
        self.part = part
        self.action = action
    }
}

public enum PartAction: Sendable, Hashable {
    case delete
    /// PKG-001: content unchanged, the entry is replaced only if strictly smaller.
    case recompressIfSmaller
    /// Content changes; always re-deflated (ADR-0002).
    case edit([XMLEdit])
    /// A worksheet changed by rule (ADR-0012); always re-deflated, like `edit`.
    case editSheet(SheetEdit)
    /// Names, links and `[N]` of a part with formulas that is not a sheet (ADR-0013). Made by the Planner only.
    case editFormulas(FormulaPartEdit)
    /// Names of cell styles and their samples in `xl/styles.xml` (ADR-0014). Made by the Planner only.
    case editStyles(StyleSheetEdit)
}

/// One cut: every element the selector matches, or one attribute of each.
public struct XMLEdit: Codable, Sendable, Hashable {
    public let selector: ElementSelector
    public let removal: Removal
    /// Exact; any other count aborts the plan (fail closed).
    public let expectedMatches: Int

    public init(selector: ElementSelector, removal: Removal, expectedMatches: Int) {
        self.selector = selector
        self.removal = removal
        self.expectedMatches = expectedMatches
    }
}

public enum Removal: Sendable, Hashable {
    /// From `<` of the start tag to the end of `/>` or of the end tag; whitespace around stays.
    case element
    /// Whitespace before the name, the name, `=` and the quoted value.
    case attribute(XMLName)
}

public enum ElementSelector: Sendable, Hashable {
    /// `<Relationship Id=…>` in a `.rels` part (OPC namespace); ids compare exactly.
    case relationship(id: String)
    /// `<Override PartName=…>` in `[Content_Types].xml`; part names compare ASCII case-insensitively.
    case contentTypeOverride(part: PartName)
    /// SpreadsheetML `pageSetup` whose `r:id` is one of `relationshipIds` (Transitional or Strict namespace).
    case pageSetup(relationshipIds: [String])
}

extension PartName {
    /// `[Content_Types].xml` or a relationship part: the parts a package-only change may edit.
    var isPackageMetadata: Bool {
        asciiLowercased == PartName.contentTypes.asciiLowercased || relationshipsSource != nil
    }
}

// MARK: - JSON: `{"kind": <case>, <named fields>}` (ADR-0008 §7, ADR-0010 §8)

extension PartAction: Codable {
    private enum Kind: String, Codable { case delete, recompressIfSmaller, edit, editSheet, editFormulas, editStyles }
    private enum CodingKeys: String, CodingKey { case kind, edits, sheet, formulas, styles }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .delete: self = .delete
        case .recompressIfSmaller: self = .recompressIfSmaller
        case .edit: self = .edit(try container.decode([XMLEdit].self, forKey: .edits))
        case .editSheet: self = .editSheet(try container.decode(SheetEdit.self, forKey: .sheet))
        case .editFormulas: self = .editFormulas(try container.decode(FormulaPartEdit.self, forKey: .formulas))
        case .editStyles: self = .editStyles(try container.decode(StyleSheetEdit.self, forKey: .styles))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .delete: try container.encode(Kind.delete, forKey: .kind)
        case .recompressIfSmaller: try container.encode(Kind.recompressIfSmaller, forKey: .kind)
        case .edit(let edits):
            try container.encode(Kind.edit, forKey: .kind)
            try container.encode(edits, forKey: .edits)
        case .editSheet(let sheet):
            try container.encode(Kind.editSheet, forKey: .kind)
            try container.encode(sheet, forKey: .sheet)
        case .editFormulas(let formulas):
            try container.encode(Kind.editFormulas, forKey: .kind)
            try container.encode(formulas, forKey: .formulas)
        case .editStyles(let styles):
            try container.encode(Kind.editStyles, forKey: .kind)
            try container.encode(styles, forKey: .styles)
        }
    }
}

extension ElementSelector: Codable {
    private enum Kind: String, Codable { case relationship, contentTypeOverride, pageSetup }
    private enum CodingKeys: String, CodingKey { case kind, id, part, relationshipIds }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .relationship: self = .relationship(id: try container.decode(String.self, forKey: .id))
        case .contentTypeOverride:
            self = .contentTypeOverride(part: try container.decode(PartName.self, forKey: .part))
        case .pageSetup:
            self = .pageSetup(relationshipIds: try container.decode([String].self, forKey: .relationshipIds))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .relationship(let id):
            try container.encode(Kind.relationship, forKey: .kind)
            try container.encode(id, forKey: .id)
        case .contentTypeOverride(let part):
            try container.encode(Kind.contentTypeOverride, forKey: .kind)
            try container.encode(part, forKey: .part)
        case .pageSetup(let ids):
            try container.encode(Kind.pageSetup, forKey: .kind)
            try container.encode(ids, forKey: .relationshipIds)
        }
    }
}

/// An attribute name: `{"kind":"attribute","localName":"id","namespace":"officeRelationships"}`; no namespace —
/// the key is absent. An unknown (`.other`) namespace has no stable token and cannot be encoded.
extension Removal: Codable {
    private enum Kind: String, Codable { case element, attribute }
    private enum CodingKeys: String, CodingKey { case kind, namespace, localName }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .element: self = .element
        case .attribute:
            let localName = try container.decode(String.self, forKey: .localName)
            guard let token = try container.decodeIfPresent(String.self, forKey: .namespace) else {
                self = .attribute(XMLName(nil, localName))
                return
            }
            guard let namespace = XMLNamespace.token(token) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .namespace, in: container, debugDescription: "unknown namespace \(token)")
            }
            self = .attribute(XMLName(namespace, localName))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .element: try container.encode(Kind.element, forKey: .kind)
        case .attribute(let name):
            try container.encode(Kind.attribute, forKey: .kind)
            try container.encode(name.localName, forKey: .localName)
            if let namespace = name.namespace {
                guard let token = namespace.token else {
                    throw EncodingError.invalidValue(
                        namespace,
                        EncodingError.Context(
                            codingPath: container.codingPath + [CodingKeys.namespace],
                            debugDescription: "an unknown namespace has no stable token"))
                }
                try container.encode(token, forKey: .namespace)
            }
        }
    }
}

extension XMLNamespace {
    /// The case name of a known namespace; nil for `.other`. A switch, so that a new case cannot be forgotten.
    var token: String? {
        switch self {
        case .spreadsheetML: "spreadsheetML"
        case .officeRelationships: "officeRelationships"
        case .drawingML: "drawingML"
        case .spreadsheetDrawing: "spreadsheetDrawing"
        case .chart: "chart"
        case .picture: "picture"
        case .extendedProperties: "extendedProperties"
        case .customProperties: "customProperties"
        case .docPropsVTypes: "docPropsVTypes"
        case .contentTypes: "contentTypes"
        case .packageRelationships: "packageRelationships"
        case .coreProperties: "coreProperties"
        case .digitalSignature: "digitalSignature"
        case .markupCompatibility: "markupCompatibility"
        case .vml: "vml"
        case .vmlOffice: "vmlOffice"
        case .vmlExcel: "vmlExcel"
        case .svg2016: "svg2016"
        case .drawing2010: "drawing2010"
        case .spreadsheetML2009: "spreadsheetML2009"
        case .spreadsheetML2010: "spreadsheetML2010"
        case .threadedComments: "threadedComments"
        case .chart2012: "chart2012"
        case .chartEx: "chartEx"
        case .excel2006: "excel2006"
        case .chartDrawing: "chartDrawing"
        case .other: nil
        }
    }

    static let named: [XMLNamespace] = [
        .spreadsheetML, .officeRelationships, .drawingML, .spreadsheetDrawing, .chart, .picture,
        .extendedProperties, .customProperties, .docPropsVTypes, .contentTypes, .packageRelationships,
        .coreProperties, .digitalSignature, .markupCompatibility, .vml, .vmlOffice, .svg2016, .drawing2010,
        .spreadsheetML2009, .spreadsheetML2010, .threadedComments, .vmlExcel,
        .chart2012, .chartEx, .excel2006, .chartDrawing,
    ]

    static func token(_ token: String) -> XMLNamespace? {
        named.first { $0.token == token }
    }
}
