/// `[Content_Types].xml`: Override by part name, then Default by extension (ECMA-376 Part 2).
public struct ContentTypes: Sendable {
    private let defaults: [String: String]  // by lower-cased extension
    private let overrides: [String: String]  // by ASCII-lower-cased part name
    /// PartName values of Overrides that have no entry in the package, sorted.
    public let overridesWithoutPart: [String]

    public func contentType(of part: PartName) -> String? {
        overrides[PackageIndex.key(part.rawValue)] ?? defaults[part.opcExtension]
    }

    /// Whether the part has an `Override` of its own.
    public func hasOverride(for part: PartName) -> Bool { overrides[PackageIndex.key(part.rawValue)] != nil }

    /// Elements that lack a required attribute are ignored. Two different types for one name are refused:
    /// which of them a reader takes is not defined.
    static func parse(
        _ bytes: [UInt8], index: PackageIndex, limits: ReadLimits
    ) throws(PartReadError) -> ContentTypes {
        let handler = ContentTypesHandler()
        let reader = XMLReader(vocabulary: ContentTypesHandler.vocabulary, limits: limits, stopsOnCancellation: false)
        _ = try reader.parse(MemoryByteSource(bytes), handler: handler)
        guard !handler.isAmbiguous else { throw PartReadError.xml(line: 0, column: 0, offset: 0) }
        var overrides: [String: String] = [:]
        var absent: [String] = []
        for (key, value) in handler.overrides {
            overrides[key] = value.type
            if index.entry(for: PartName(rawValue: value.name))?.part == nil { absent.append(value.name) }
        }
        return ContentTypes(defaults: handler.defaults, overrides: overrides, overridesWithoutPart: absent.sorted())
    }
}

private final class ContentTypesHandler: XMLEventHandler {
    private static let defaultElement = XMLName(.contentTypes, "Default")
    private static let overrideElement = XMLName(.contentTypes, "Override")
    private static let extensionAttribute = XMLName(nil, "Extension")
    private static let partNameAttribute = XMLName(nil, "PartName")
    private static let typeAttribute = XMLName(nil, "ContentType")
    static let vocabulary = XMLVocabulary([
        defaultElement, overrideElement, extensionAttribute, partNameAttribute, typeAttribute,
    ])

    private let defaultID = vocabulary.id(of: defaultElement)
    private let overrideID = vocabulary.id(of: overrideElement)
    private let extensionID = vocabulary.id(of: extensionAttribute)
    private let partNameID = vocabulary.id(of: partNameAttribute)
    private let typeID = vocabulary.id(of: typeAttribute)

    private(set) var defaults: [String: String] = [:]
    private(set) var overrides: [String: (name: String, type: String)] = [:]
    private(set) var isAmbiguous = false

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        guard element.depth > 0 else { return .proceed }
        guard let name = element.name, let typeID, let type = element.attribute(typeID) else { return .skipChildren }
        if name == defaultID, let extensionID, let value = element.attribute(extensionID) {
            let key = value.lowercased()
            if let known = defaults[key], known != type {
                isAmbiguous = true
                return .stop
            }
            defaults[key] = type
        } else if name == overrideID, let partNameID, let value = element.attribute(partNameID) {
            let key = PackageIndex.key(value)
            if let known = overrides[key], known.type != type {
                isAmbiguous = true
                return .stop
            }
            overrides[key] = (value, type)
        }
        return .skipChildren
    }
}
