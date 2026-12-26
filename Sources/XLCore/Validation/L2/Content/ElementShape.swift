import XLPackage

/// An element as it must be in the copy: the one of the source with the confirmed edits made in it. The bytes are made
/// by the cutter; this is what they have to say, worked out from the list alone.
struct ElementShape {
    enum Name {
        case written(ObservedName)
        case given(XMLName)

        func isName(_ name: ObservedName) -> Bool {
            switch self {
            case .written(let own): isSameText(own.uri, name.uri) && isSameText(own.local, name.local)
            case .given(let own): name.isName(own)
            }
        }
    }

    var name: Name
    var attributes: [(name: Name, value: String)] = []
    var text = ""
    var children: [ElementShape] = []
    /// Children have come or gone: `count` may follow them. Excel reads both.
    var otherCount: String?
    /// Blanks around children say nothing.
    var isList = false
    /// `xml:space` may be there: the text was cut, but began with a blank before.
    var mayKeepSpace = false

    static let space = ObservedName(uri: "http://www.w3.org/XML/1998/namespace", local: "space")

    init(_ name: Name) { self.name = name }

    init(_ element: ObservedElement) {
        name = .written(ObservedName(uri: element.uri, local: element.name))
        attributes = element.attributes.map { (.written($0.name), $0.value) }
        text = element.text
        children = element.children.map(ElementShape.init)
        isList = !children.isEmpty
    }

    init(_ element: SmallElement) {
        name = .given(element.name)
        attributes = element.attributes.map { (.given($0.name), $0.value) }
        text = element.text
        children = element.children.map(ElementShape.init)
        isList = !children.isEmpty
        if name.isText { keepBlanks(of: nil) }
    }

    func attribute(_ local: String) -> String? {
        attributes.first { $0.name.isName(ObservedName(uri: "", local: local)) }?.value
    }

    /// An empty text is a text without anything in it, so nothing here is optional.
    func isSame(as element: ObservedElement) -> Bool {
        guard name.isName(ObservedName(uri: element.uri, local: element.name)) else { return false }
        let written = element.attributes
        var isMatched = 0
        for (name, value) in attributes {
            guard let other = written.first(where: { name.isName($0.name) }) else { return false }
            let isCount = otherCount != nil && name.isName(ObservedName(uri: "", local: "count"))
            guard isSameText(value, other.value) || isCount && isSameText(otherCount, other.value) else { return false }
            isMatched += 1
        }
        if written.count != isMatched {
            let isSpace = written.contains { $0.name == Self.space && $0.value == "preserve" }
            guard mayKeepSpace, isSpace, written.count == isMatched + 1 else { return false }
        }
        let inside = element.children
        guard inside.count == children.count, isSameContent(element.text) else { return false }
        return zip(children, inside).allSatisfy { $0.isSame(as: $1) }
    }

    private func isSameContent(_ other: String) -> Bool {
        isSameText(text, other)
            || isList && text.utf8.allSatisfy(XMLText.isBlank) && other.utf8.allSatisfy(XMLText.isBlank)
    }

    /// Of a string: the text of its runs, without the reading aids of Japanese.
    var visibleText: String {
        children.map { child in
            if child.isNamed("t") { return child.text }
            return child.isNamed("r") ? child.children.filter { $0.isNamed("t") }.map(\.text).joined() : ""
        }.joined()
    }

    private func isNamed(_ local: String) -> Bool {
        switch name {
        case .written(let name): name.isName(XMLName(.spreadsheetML, local))
        case .given(let name): name == XMLName(.spreadsheetML, local)
        }
    }

    // MARK: edits

    /// One operation inside of an element: the steps from it, in the source.
    struct Edit {
        let path: ArraySlice<NodeStep>
        let operation: ContentOperation
        /// Whoever asks for it.
        let id: Int
    }

    /// An edit that changes nothing, does not fit its place, or contradicts another one.
    struct Misfit: Error {
        let id: Int
    }

    /// nil: the element is gone.
    static func expected(_ element: ObservedElement, _ edits: [Edit]) throws(Misfit) -> ElementShape? {
        if edits.isEmpty { return ElementShape(element) }
        let own = edits.filter(\.path.isEmpty)
        if let gone = own.first(where: { if case .remove = $0.operation { true } else { false } }) {
            if let other = edits.first(where: { $0.id != gone.id }) { throw Misfit(id: other.id) }
            return nil
        }

        var byChild: [Int: [Edit]] = [:]
        let children = element.children
        for edit in edits {
            guard let step = edit.path.first else { continue }
            guard children.indices.contains(step.index), isSameText(children[step.index].name, step.name) else {
                throw Misfit(id: edit.id)
            }
            byChild[step.index, default: []].append(
                Edit(path: edit.path.dropFirst(), operation: edit.operation, id: edit.id))
        }
        var shapes: [[ElementShape]] = []
        for (index, child) in children.enumerated() {
            let shape = try expected(child, byChild[index] ?? [])
            shapes.append(shape.map { [$0] } ?? [])
        }

        var shape = ElementShape(.written(ObservedName(uri: element.uri, local: element.name)))
        shape.attributes = element.attributes.map { (.written($0.name), $0.value) }
        shape.text = element.text
        shape.isList = !children.isEmpty
        var inserted: [Int: [ElementShape]] = [:]
        var order: [Int]?
        var done: [ContentOperation] = []
        for edit in own {
            guard !done.contains(where: { isSameTarget($0, edit.operation) }) else { throw Misfit(id: edit.id) }
            // any number of new children may come to one place
            if case .insert = edit.operation {} else { done.append(edit.operation) }
            switch edit.operation {
            case .insert(let small, let index):
                guard 0...children.count ~= index else { throw Misfit(id: edit.id) }
                inserted[index, default: []].append(ElementShape(small))
                shape.isList = true
            case .reorder(let new):
                guard new.sorted() == Array(children.indices), new != Array(children.indices) else {
                    throw Misfit(id: edit.id)
                }
                order = new
            default:
                guard shape.apply(edit.operation, isNew: false) else { throw Misfit(id: edit.id) }
            }
        }
        for index in order ?? Array(children.indices) { shape.children += (inserted[index] ?? []) + shapes[index] }
        shape.children += inserted[children.count] ?? []
        let isCounted = !done.contains { isSameTarget($0, .setAttribute(XMLName(nil, "count"), nil)) }
        if isCounted, shape.children.count != children.count, shape.attribute("count") != nil {
            shape.otherCount = String(shape.children.count)
        }
        return shape
    }

    private static func isSameTarget(_ a: ContentOperation, _ b: ContentOperation) -> Bool {
        switch (a, b) {
        case (.setAttribute(let a, _), .setAttribute(let b, _)): a == b
        case (.setText, .setText), (.reorder, .reorder), (.setNamespace, .setNamespace): true
        default: false
        }
    }

    /// False: nothing would change, or it is no operation for an element.
    private mutating func apply(_ operation: ContentOperation, isNew: Bool) -> Bool {
        switch operation {
        case .setText(let new):
            guard !isSameText(text, new) else { return false }
            let old = text
            text = new
            if name.isText { keepBlanks(of: isNew ? nil : old) }
            return true
        case .setAttribute(let name, let value): return set(name, value)
        case .setNamespace(let uri):
            guard case .written(let old) = name, !isSameText(old.uri, uri) else { return false }
            name = .written(ObservedName(uri: uri, local: old.local))
            return true
        case .setFormula, .setArrayFormula, .setInlineString, .remove, .reorder, .insert: return false
        }
    }

    private mutating func set(_ name: XMLName, _ value: String?) -> Bool {
        let index = attributes.firstIndex { attribute in
            switch attribute.name {
            case .written(let own): own.isName(name)
            case .given(let own): own == name
            }
        }
        guard let index else {
            guard let value else { return false }
            attributes.append((.given(name), value))
            return true
        }
        guard !isSameText(attributes[index].value, value) else { return false }
        if let value { attributes[index].value = value } else { attributes.remove(at: index) }
        return true
    }

    /// A reader may drop a blank at the edge of a text without `xml:space="preserve"`. At the end it is new, so the copy
    /// has to say it; at the start of a cut text it was there before us, and either is right. `old` nil: a new text.
    private mutating func keepBlanks(of old: String?) {
        guard !attributes.contains(where: { $0.name.isName(Self.space) }) else { return }
        let isStart = WrittenText.isBlank(text.utf8.first)
        if WrittenText.isBlank(text.utf8.last) || isStart && !WrittenText.isBlank(old?.utf8.first) {
            attributes.append((.written(Self.space), "preserve"))
        } else if isStart {
            mayKeepSpace = true
        }
    }

    // MARK: cells

    /// An operation on a cell, or inside of one.
    enum CellEdit {
        case field(CellField, ContentOperation)
        case inside(ArraySlice<NodeStep>, ContentOperation)
    }

    /// `clearsValue`: with a value that has to be calculated anew the type that described it goes.
    static func expectedCell(
        _ old: ObservedElement?, _ address: CellAddress, _ edits: [(edit: CellEdit, id: Int)], clearsValue: Bool
    ) throws(Misfit) -> ElementShape {
        var shape: ElementShape
        if let old {
            var inside: [Edit] = []
            for (edit, id) in edits {
                if case .inside(let path, let operation) = edit {
                    inside.append(Edit(path: path, operation: operation, id: id))
                }
            }
            guard let edited = try expected(old, inside) else { throw Misfit(id: inside.first?.id ?? 0) }
            shape = edited
        } else {
            shape = ElementShape(.given(XMLName(.spreadsheetML, "c")))
            shape.attributes = [(.given(XMLName(nil, "r")), address.description)]
        }
        shape.isList = true
        var fields: Set<CellField> = []
        for (edit, id) in edits {
            guard case .field(let field, let operation) = edit else {
                if old == nil { throw Misfit(id: id) }
                continue
            }
            let isNew = fields.insert(field).inserted
            guard isNew, old != nil || field == .content, shape.apply(field, operation, at: address) else {
                throw Misfit(id: id)
            }
        }
        if clearsValue || fields.contains(.value) && shape.child("f") != nil && shape.child("v") == nil {
            if let value = shape.child("v") { shape.children.remove(at: value) }
            _ = shape.set(XMLName(nil, "t"), nil)
        }
        return shape
    }

    private func child(_ local: String) -> Int? {
        children.firstIndex { $0.isNamed(local) }
    }

    private mutating func apply(_ field: CellField, _ operation: ContentOperation, at address: CellAddress) -> Bool {
        let type = XMLName(nil, "t")
        switch (field, operation) {
        case (.formula, .setFormula(let text)):
            guard let index = child("f") else { return false }
            guard !children[index].attributes.isEmpty || !isSameText(children[index].text, text) else { return false }
            children[index].attributes = []
            children[index].text = text
        case (.formula, .setArrayFormula(let text)):
            guard let index = child("f") else { return false }
            children[index].attributes = [
                (.given(type), "array"), (.given(XMLName(nil, "ref")), address.description),
            ]
            children[index].text = text
        case (.formula, .setText(let text)):
            guard let index = child("f"), children[index].apply(.setText(text), isNew: false) else { return false }
        case (.formula, .remove):
            guard let index = child("f") else { return false }
            children.remove(at: index)
        case (.value, .setText(let text)):
            if let index = child("v") { return children[index].apply(.setText(text), isNew: false) }
            var value = ElementShape(.given(XMLName(.spreadsheetML, "v")))
            value.text = text
            children.insert(value, at: child("f").map { $0 + 1 } ?? 0)
        case (.value, .remove):
            guard let index = child("v") else { return false }
            children.remove(at: index)
        case (.type, .setText(let text)): return set(type, text)
        case (.type, .remove): return set(type, nil)
        case (.content, .setInlineString(let string)):
            var text = ElementShape(.given(XMLName(.spreadsheetML, "t")))
            text.text = string
            text.keepBlanks(of: nil)
            var inline = ElementShape(.given(XMLName(.spreadsheetML, "is")))
            inline.children = [text]
            inline.isList = true
            children = [inline]
            _ = set(type, "inlineStr")
        case (.content, .remove):
            guard !children.isEmpty || attribute("t") != nil else { return false }
            children = []
            _ = set(type, nil)
        default: return false
        }
        return true
    }
}

extension ElementShape.Name {
    /// `t` of a text; no other element here holds blanks a reader may drop.
    fileprivate var isText: Bool {
        switch self {
        case .written(let name): name.isName(XMLName(.spreadsheetML, "t"))
        case .given(let name): name == XMLName(.spreadsheetML, "t")
        }
    }
}
