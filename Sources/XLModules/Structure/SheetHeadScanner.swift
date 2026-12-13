/// The start of a sheet part: `sheetPr/@codeName` and `dimension/@ref` (techcard A-02, §2.3).
enum SheetHeadScanner {
    struct Head: Sendable, Equatable {
        var codeName: String?
        var dimension: String?
    }

    private static let sheetPr = XMLName(.spreadsheetML, "sheetPr")
    private static let dimension = XMLName(.spreadsheetML, "dimension")
    private static let codeName = XMLName(nil, "codeName")
    private static let ref = XMLName(nil, "ref")
    private static let names = Names([sheetPr, dimension, codeName, ref])

    /// The order of `CT_Worksheet` is fixed (ECMA-376 Part 1 §18.3.1.99): parsing stops at the first child
    /// of the root that is neither `sheetPr` nor `dimension`, so `<sheetData>` is never read.
    static func scan(_ source: some ByteSource, limits: ReadLimits) throws -> Scanned<Head> {
        var head = Head()
        let handler = ElementStream(vocabulary: names.vocabulary) { depth, element in
            guard depth == 1 else { return .proceed }
            if element.name == names[sheetPr] {
                head.codeName = names.attribute(codeName, of: element)
            } else if element.name == names[dimension] {
                head.dimension = names.attribute(ref, of: element)
            } else {
                return .stop
            }
            return .proceed
        }
        let summary = try readXML(source, vocabulary: names.vocabulary, limits: limits, handler: handler)
        return Scanned(value: head, conformance: summary.rootConformance)
    }

    /// `dimension` reaches the last row or the last column of a sheet (the `largeDimension` signal).
    static func isLarge(_ ref: String) -> Bool {
        let end = (ref.split(separator: ":").last ?? "").filter { $0 != "$" }
        let column = end.prefix { !("0"..."9").contains($0) }
        let row = end.dropFirst(column.count)
        return row == "1048576" || column.uppercased() == "XFD"
    }
}
