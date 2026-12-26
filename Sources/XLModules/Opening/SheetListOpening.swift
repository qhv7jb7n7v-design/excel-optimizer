// The rule of card A-09 for the list of sheets: a workbook without one. That none is visible is a finding of A-02.

import XLCore
import XLPackage

enum SheetListOpening {
    /// Excel needs a sheet. False also when the list cannot be read: that is another cause, or none.
    static func isEmpty(in package: any ReadOnlyPackage, main: PartName, context: AnalysisContext) throws -> Bool {
        if context.sheets.source == .workbookXML, !context.sheets.entries.isEmpty { return false }
        // the directory looks at the beginning of the part only, and does not tell why it found nothing
        let pass = SheetListPass()
        _ = try readXML(
            package.stream(main), vocabulary: SheetListPass.vocabulary, limits: context.limits, handler: pass)
        return !pass.hasSheet
    }
}

/// Whether a sheet is listed anywhere, inside of an element nobody knows, too.
private final class SheetListPass: XMLEventHandler {
    private static let sheet = XMLName(.spreadsheetML, "sheet")
    static let vocabulary = XMLVocabulary([sheet])

    private let sheetID = vocabulary.id(of: sheet)
    private(set) var hasSheet = false

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        guard element.name != nil, element.name == sheetID else { return .proceed }
        hasSheet = true
        return .stop
    }
}
