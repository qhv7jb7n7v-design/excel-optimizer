import XLPackage

/// Corrections of the package itself (design 7.1, section 3): a relationship is taken away, led elsewhere or written
/// for a sheet that lost its own. Everything the check of the copy (L1) would refuse is refused here, before the person
/// ticks anything; its code is not used. Reads the lists of relationships and `[Content_Types].xml`, writes nothing.
package struct ContentPackageEdits {
    struct Element {
        let index: Int
        let id: [UInt8]
        let kind: RelationshipKind
    }

    private static let relationship = XMLName(.packageRelationships, "Relationship")
    private static let id = XMLName(nil, "Id")
    private static let type = XMLName(nil, "Type")
    private static let target = XMLName(nil, "Target")
    private static let override = XMLName(.contentTypes, "Override")
    private static let partName = XMLName(nil, "PartName")
    private static let worksheetURI = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet"
    private static let worksheetType =
        "application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"

    private let package: any ReadOnlyPackage
    private let context: AnalysisContext

    package init(_ package: any ReadOnlyPackage, context: AnalysisContext) {
        self.package = package
        self.context = context
    }

    /// Takes away relationships whose target is not in the file, each with the declaration of that target; those of the
    /// package itself too (`docProps`). In the order of `relationships`; two that lead to one lost part share its
    /// declaration, so it goes with the first.
    ///
    /// nil in place of one: its target is there, perhaps under another spelling, or its `Id` stands twice. The owner of
    /// the relationship may still name the `Id`; to take that away is for the module.
    package func removal(of relationships: [Relationship]) throws(PartReadError) -> [[ContentEdit]?] {
        var elements: [PartName: [Element]] = [:]
        var declared: [(index: Int, name: String)]?
        let present = Set(context.index.entries.compactMap(\.part).map(Self.loose))
        var result: [[ContentEdit]?] = []
        for relationship in relationships {
            guard case .missingPart(let target) = relationship.target, !present.contains(Self.loose(target)),
                let part = relationshipsPart(of: relationship.source)
            else {
                result.append(nil)
                continue
            }
            if elements[part] == nil { elements[part] = try self.elements(of: part) }
            let own = elements[part, default: []].filter { $0.id == Array(relationship.id.utf8) }
            guard own.count == 1, let element = own.first else {
                result.append(nil)
                continue
            }
            var edits = [
                ContentEdit(
                    part: part, site: .node([NodeStep("Relationship", element.index)]), operation: .remove)
            ]
            if declared == nil { declared = try declarations() }
            let overrides = declared ?? []
            let isOfTarget = { (name: String) in PartName(rawValue: name).asciiLowercased == target.asciiLowercased }
            edits += overrides.filter { isOfTarget($0.name) }.map {
                ContentEdit(
                    part: spelling(of: .contentTypes), site: .node([NodeStep("Override", $0.index)]),
                    operation: .remove)
            }
            declared = overrides.filter { !isOfTarget($0.name) }
            result.append(edits)
        }
        return result
    }

    /// Binds the sheet that says `id` in the workbook to a worksheet that nothing leads to: the relationship of this
    /// `id` leads there from now on, or, when the workbook has none, one is written after the last.
    ///
    /// nil: `id` is taken or stands twice, the workbook has no list of relationships, the part is no worksheet or has an
    /// owner, or its name has a space, which Excel does not open.
    package func binding(_ sheet: PartName, to id: String) throws(PartReadError) -> ContentEdit? {
        guard !id.isEmpty, let workbook = context.format.mainPart, let rels = relationshipsPart(of: workbook),
            let part = context.index.entry(for: sheet)?.part, !context.graph.isReachable(part),
            context.graph.contentTypes.contentType(of: part)?.lowercased() == Self.worksheetType,
            !Self.unescaped(part.rawValue).contains(" ")
        else { return nil }
        // relative where no step up is needed, else from the root
        let folder = workbook.rawValue.lastIndex(of: "/").map { workbook.rawValue[...$0] } ?? "/"
        let target =
            part.rawValue.hasPrefix(folder) ? String(part.rawValue.dropFirst(folder.count)) : part.rawValue
        guard PartName.resolve(target: target, from: workbook) == part else { return nil }

        let handler = RootChildren(elements: [Self.relationship], attributes: [Self.id, Self.type])
        try read(rels, handler)
        let own = Self.elements(handler.children).filter { $0.id == Array(id.utf8) }
        guard let element = own.first else {
            let attributes: [SmallElement.Attribute] = [
                .init(Self.id, id), .init(Self.type, Self.worksheetURI), .init(Self.target, target),
            ]
            return SmallElement(Self.relationship, attributes).map {
                ContentEdit(
                    part: rels, site: .node([]), operation: .insert($0, before: handler.children.count))
            }
        }
        guard own.count == 1, element.kind == .worksheet,
            case .missingPart? = context.graph.relationship(from: workbook, id: id)?.target
        else { return nil }
        return ContentEdit(
            part: rels, site: .node([NodeStep("Relationship", element.index)]),
            operation: .setAttribute(Self.target, target))
    }

    /// The relationships in `part` as `NodeStep` counts them.
    func elements(of part: PartName) throws(PartReadError) -> [Element] {
        let handler = RootChildren(elements: [Self.relationship], attributes: [Self.id, Self.type])
        try read(part, handler)
        return Self.elements(handler.children)
    }

    private static func elements(_ children: [RootChildren.Child]) -> [Element] {
        children.enumerated().compactMap { index, child in
            guard child.name == relationship else { return nil }
            return Element(
                index: index, id: Array((child.values[id] ?? "").utf8),
                kind: RelationshipKind(typeURI: child.values[type] ?? ""))
        }
    }

    private func declarations() throws(PartReadError) -> [(index: Int, name: String)] {
        let handler = RootChildren(elements: [Self.override], attributes: [Self.partName])
        try read(spelling(of: .contentTypes), handler)
        return handler.children.enumerated().compactMap { index, child in
            child.name == Self.override ? (index, child.values[Self.partName] ?? "") : nil
        }
    }

    /// nil: there is none, or it must be copied as it is.
    private func relationshipsPart(of source: PartName?) -> PartName? {
        guard let part = context.index.entry(for: source?.relationshipsPart ?? .rootRelationships)?.part,
            !context.graph.hollowRelationshipParts.contains(part)
        else { return nil }
        return part
    }

    private func spelling(of part: PartName) -> PartName { context.index.entry(for: part)?.part ?? part }

    /// Small parts, read to the end.
    private func read(_ part: PartName, _ handler: RootChildren) throws(PartReadError) {
        let reader = XMLReader(vocabulary: handler.vocabulary, limits: context.limits, stopsOnCancellation: false)
        _ = try reader.parse(try package.stream(part), handler: handler)
    }

    // MARK: names

    /// A name read more loosely than Excel does: what is there under another spelling is not lost.
    private static func loose(_ part: PartName) -> String {
        let path = unescaped(part.rawValue).prefix { $0 != "#" }.replacing("\\", with: "/")
        return PartName.resolve(target: String(path), from: nil).rawValue.lowercased()
    }

    private static func unescaped(_ name: String) -> String {
        var bytes: [UInt8] = []
        var rest = Array(name.utf8)[...]
        while let byte = rest.popFirst() {
            if byte == UInt8(ascii: "%"), rest.count >= 2, rest.prefix(2).allSatisfy({ hexDigits.contains($0) }),
                let value = UInt8(String(decoding: rest.prefix(2), as: UTF8.self), radix: 16)
            {
                bytes.append(value)
                rest = rest.dropFirst(2)
            } else {
                bytes.append(byte)
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static let hexDigits = Set("0123456789abcdefABCDEF".utf8)
}

/// The children of the root with the numbers `NodeStep` counts them by.
final class RootChildren: XMLEventHandler {
    struct Child {
        /// nil: not among the names asked for.
        var name: XMLName?
        var values: [XMLName: String] = [:]
    }

    let vocabulary: XMLVocabulary
    private let elements, attributes: [XMLName]
    private let root: XMLName?
    private(set) var children: [Child] = []
    /// Whether the root is `root`.
    private(set) var hasRoot = false

    init(elements: [XMLName], attributes: [XMLName], root: XMLName? = nil) {
        self.elements = elements
        self.attributes = attributes
        self.root = root
        vocabulary = XMLVocabulary(elements + attributes + [root].compactMap(\.self))
    }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        guard element.depth > 0 else {
            if let root, let id = element.name { hasRoot = vocabulary.id(of: root) == id }
            return .proceed
        }
        var child = Child()
        if let id = element.name {
            child.name = elements.first { vocabulary.id(of: $0) == id }
            for name in attributes {
                if let id = vocabulary.id(of: name), let value = element.attribute(id) { child.values[name] = value }
            }
        }
        children.append(child)
        return .skipChildren
    }
}
