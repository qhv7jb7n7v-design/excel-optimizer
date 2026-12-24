import XLCore
import XLPackage

/// What a part is by its own first element. The type of a relationship and the content type are words of the file
/// and may be wrong; where a wrong word would cost data, the modules look here.
enum PartRoot: CaseIterable {
    case calcChain, chartsheet, dialogsheet, table, pivotTable, comments, threadedComments

    private var name: XMLName {
        switch self {
        case .calcChain: XMLName(.spreadsheetML, "calcChain")
        case .chartsheet: XMLName(.spreadsheetML, "chartsheet")
        case .dialogsheet: XMLName(.spreadsheetML, "dialogsheet")
        case .table: XMLName(.spreadsheetML, "table")
        case .pivotTable: XMLName(.spreadsheetML, "pivotTableDefinition")
        case .comments: XMLName(.spreadsheetML, "comments")
        case .threadedComments: XMLName(.threadedComments, "ThreadedComments")
        }
    }

    private static let names = Names(allCases.map(\.name))

    /// nil: another element, not XML, or not readable. Only the start of the part is read. Throws
    /// `PartReadError.io`, `limitExceeded` (we stopped, another program may read on) and `CancellationError` only.
    static func read(_ part: PartName, _ package: any ReadOnlyPackage, limits: ReadLimits) throws -> PartRoot? {
        var root: PartRoot?
        let handler = ElementStream(vocabulary: names.vocabulary) { _, element in
            root = allCases.first { element.name != nil && element.name == names[$0.name] }
            return .stop
        }
        do {
            _ = try readXML(package.stream(part), vocabulary: names.vocabulary, limits: limits, handler: handler)
        } catch let error as PartReadError {
            switch error {
            case .io, .limitExceeded: throw error
            default: return nil
            }
        }
        return root
    }
}
