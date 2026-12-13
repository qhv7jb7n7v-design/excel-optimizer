// One pass over a part, with markup compatibility resolved as the A-02 reference does.

/// No extension namespace counts as understood: `mc:Choice` is skipped, `mc:AlternateContent` and
/// `mc:Fallback` are transparent (ECMA-376 Part 3). Depths given to the callbacks do not count wrappers.
final class ElementStream: XMLEventHandler {
    static let choice = XMLName(.markupCompatibility, "Choice")

    private let choiceID: XMLNameID?
    private var wrappers: [Int] = []  // XML depths of the open transparent elements
    private let onStart: (Int, borrowing XMLStartElement) -> XMLDirective
    private let onEnd: (Int, XMLNameID?) -> Void
    private let onText: (String) -> Void

    init(
        vocabulary: XMLVocabulary,
        onStart: @escaping (Int, borrowing XMLStartElement) -> XMLDirective,
        onEnd: @escaping (Int, XMLNameID?) -> Void = { _, _ in },
        onText: @escaping (String) -> Void = { _ in }
    ) {
        choiceID = vocabulary.id(of: Self.choice)
        self.onStart = onStart
        self.onEnd = onEnd
        self.onText = onText
    }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        if element.namespace == .markupCompatibility {
            if element.name == choiceID { return .skipChildren }
            wrappers.append(element.depth)
            return .proceed
        }
        return onStart(element.depth - wrappers.count, element)
    }

    func end(_ name: XMLNameID?, depth: Int) -> XMLDirective {
        if wrappers.last == depth {
            wrappers.removeLast()
        } else if name == nil || name != choiceID {
            onEnd(depth - wrappers.count, name)
        }
        return .proceed
    }

    func text(_ value: String, of name: XMLNameID?, depth: Int) -> XMLDirective {
        onText(value)
        return .proceed
    }
}

/// The names one scanner cares about.
struct Names: Sendable {
    let vocabulary: XMLVocabulary

    init(_ names: [XMLName]) {
        vocabulary = XMLVocabulary(names + [ElementStream.choice])
    }

    subscript(name: XMLName) -> XMLNameID? { vocabulary.id(of: name) }

    func attribute(_ name: XMLName, of element: borrowing XMLStartElement) -> String? {
        guard let id = vocabulary.id(of: name) else { return nil }
        return element.attribute(id)
    }

    /// An attribute that goes to the report as free text, cut to the report's limit.
    func text(_ name: XMLName, of element: borrowing XMLStartElement) -> String? {
        attribute(name, of: element).map(XMLValues.clipped)
    }

    func has(_ name: XMLName, in element: borrowing XMLStartElement) -> Bool {
        guard let id = vocabulary.id(of: name) else { return false }
        return element.hasAttribute(id)
    }
}

/// What one part gave, with the variant of its root element (nil for package and Microsoft namespaces).
struct Scanned<Value: Sendable>: Sendable {
    let value: Value
    let conformance: Conformance?
}
