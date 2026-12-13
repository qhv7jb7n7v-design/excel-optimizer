/// Counts the child elements of the nine collections of `styles.xml` (ECMA-376 Part 1 §18.8); `@count` is
/// optional there and only checked against the number of children.
enum StylesCounter {
    private static let collections: [(name: String, child: String)] = [
        ("numFmts", "numFmt"), ("fonts", "font"), ("fills", "fill"), ("borders", "border"),
        ("cellStyleXfs", "xf"), ("cellXfs", "xf"), ("cellStyles", "cellStyle"), ("dxfs", "dxf"),
        ("tableStyles", "tableStyle"),
    ]
    private static let count = XMLName(nil, "count")
    private static let builtinId = XMLName(nil, "builtinId")
    private static let names = Names(
        collections.flatMap { [XMLName(.spreadsheetML, $0.name), XMLName(.spreadsheetML, $0.child)] }
            + [count, builtinId])

    static func scan(_ source: some ByteSource, limits: ReadLimits) throws -> Scanned<StyleCounts> {
        let ids = collections.map {
            (collection: names[XMLName(.spreadsheetML, $0.name)], child: names[XMLName(.spreadsheetML, $0.child)])
        }
        var found = [Int](repeating: 0, count: collections.count)
        var declared = [String?](repeating: nil, count: collections.count)
        var builtIn = 0
        var current: Int?
        let handler = ElementStream(vocabulary: names.vocabulary) { depth, element in
            if depth == 1 {
                current = ids.firstIndex { element.name != nil && element.name == $0.collection }
                if let current, let text = names.attribute(count, of: element) { declared[current] = text }
            } else if depth == 2, let current, element.name != nil, element.name == ids[current].child {
                found[current] += 1
                if collections[current].name == "cellStyles", names.has(builtinId, in: element) { builtIn += 1 }
            }
            return .proceed
        }
        let summary = try readXML(source, vocabulary: names.vocabulary, limits: limits, handler: handler)

        func total(_ name: String) -> Int {
            collections.firstIndex { $0.name == name }.map { found[$0] } ?? 0
        }
        let mismatches = collections.indices
            .filter { index in declared[index].map { $0 != String(found[index]) } ?? false }
            .map { collections[$0].name }
        let counts = StyleCounts(
            numFmts: total("numFmts"), fonts: total("fonts"), fills: total("fills"), borders: total("borders"),
            cellStyleXfs: total("cellStyleXfs"), cellXfs: total("cellXfs"), dxfs: total("dxfs"),
            cellStylesBuiltIn: builtIn, cellStylesCustom: total("cellStyles") - builtIn,
            tableStylesCustom: total("tableStyles"), declaredCountMismatches: mismatches)
        return Scanned(value: counts, conformance: summary.rootConformance)
    }
}
