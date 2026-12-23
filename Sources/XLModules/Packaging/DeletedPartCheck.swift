import XLCore
import XLPackage

/// Whether a part is what the relationship to it says (PKG-003 §2.3, META-001 §2.1–2.2). In a damaged workbook a
/// relationship of the type "calculation chain" may lead to the styles or to a sheet: deleting its target would
/// lose data. The content type must agree; for the chain, the content as well.
enum DeletedPartCheck {
    private static let calcChain = XMLName(.spreadsheetML, "calcChain")
    private static let names = Names([calcChain])
    /// `BrtBeginCalcChain$` (MS-XLSB), the first record of the chain in every .xlsb of the corpora.
    private static let beginCalcChain: UInt16 = 528

    private static func type(of part: PartName, _ context: AnalysisContext) -> String {
        (context.graph.contentTypes.contentType(of: part) ?? "").lowercased()
    }

    static func isThumbnail(_ part: PartName, _ context: AnalysisContext) -> Bool {
        type(of: part, context).hasPrefix("image/")
    }

    static func isPrinterSettings(_ part: PartName, _ context: AnalysisContext) -> Bool {
        type(of: part, context) == "application/vnd.openxmlformats-officedocument.spreadsheetml.printersettings"
    }

    /// False also for a part that cannot be read. Throws `PartReadError.io` and `CancellationError` only.
    static func isCalcChain(
        _ part: PartName, _ package: any ReadOnlyPackage, _ context: AnalysisContext
    ) throws -> Bool {
        do {
            switch type(of: part, context) {
            case "application/vnd.ms-excel.calcchain":
                var reader = XLSBRecordReader(try package.stream(part), maxRecordBytes: 64 << 10)
                return try reader.next()?.type == beginCalcChain
            case "application/vnd.openxmlformats-officedocument.spreadsheetml.calcchain+xml":
                var isChain = false
                let handler = ElementStream(vocabulary: names.vocabulary) { _, element in
                    isChain = element.name != nil && element.name == names[calcChain]
                    return .stop
                }
                _ = try readXML(
                    package.stream(part), vocabulary: names.vocabulary, limits: context.limits, handler: handler)
                return isChain
            default: return false
            }
        } catch let error as PartReadError {
            if case .io = error { throw error }
            return false
        }
    }
}
