import XLPackage

/// The names of the built-in cell styles of a book: `cellStyle` with `builtinId` in `styles.xml` (ECMA-376 Part 1,
/// §18.8.7†). They stay (Excel writes them in the language of its interface: `Normal`, `Обычный`), so a table that
/// names one of them (`dataCellStyle="Comma"`) keeps the name; any other name it gives is replaced as `styles.xml`
/// replaces it (p110 of L3 0.2 has `dataCellStyle`).
enum BuiltinCellStyles {
    /// More names than this is no `styles.xml` of Excel: no name is kept then, and references are replaced.
    static let maxNames = 65_536

    static func read(_ part: PartName, in package: any ReadOnlyPackage, limits: ReadLimits) -> Set<String> {
        guard let source = try? package.stream(part) else { return [] }
        let handler = Handler()
        guard (try? readXML(source, vocabulary: Handler.vocabulary, limits: limits, handler: handler)) != nil,
            handler.names.count <= maxNames
        else { return [] }
        return handler.names
    }

    private final class Handler: XMLEventHandler {
        private static let cellStyle = XMLName(.spreadsheetML, "cellStyle")
        private static let name = XMLName(nil, "name")
        private static let builtinId = XMLName(nil, "builtinId")
        static let vocabulary = XMLVocabulary([cellStyle, name, builtinId])

        private(set) var names: Set<String> = []

        func start(_ element: borrowing XMLStartElement) -> XMLDirective {
            guard element.name != nil, element.name == Self.vocabulary.id(of: Self.cellStyle),
                let builtinID = Self.vocabulary.id(of: Self.builtinId), element.attribute(builtinID) != nil,
                let nameID = Self.vocabulary.id(of: Self.name), let name = element.attribute(nameID)
            else { return .proceed }
            names.insert(name)
            return names.count > BuiltinCellStyles.maxNames ? .stop : .proceed
        }
    }
}
