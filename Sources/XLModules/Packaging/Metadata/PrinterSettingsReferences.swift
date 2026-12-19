// META-001 — who in a sheet refers to a printer-settings relationship (techcard META-001 §2.2, item 4).

/// Every use of the given relationship ids in a sheet or chart sheet: the `r:id` of a `pageSetup` (the one use
/// that may be cut) and any other attribute in the relationships namespace (which forbids the deletion).
///
/// The namespace is what counts, never the prefix. libxml2 hands out only the attributes that are named in the
/// vocabulary, so the names of ECMA-376 for that namespace are listed; a use under a name that is not listed
/// stays in the sheet and L1 refuses the result (check 5: no `r:*` with a removed id), never a damaged file.
final class PrinterSettingsReferences: XMLEventHandler {
    private static let pageSetup = XMLName(.spreadsheetML, "pageSetup")
    private static let sheetData = XMLName(.spreadsheetML, "sheetData")
    private static let idName = XMLName(.officeRelationships, "id")
    /// `r:*` attributes of ECMA-376 Part 1 (SpreadsheetML, DrawingML, VML, DrawingML diagrams).
    private static let otherNames = ["embed", "link", "pict", "dm", "lo", "qs", "cs", "href"]
        .map { XMLName(.officeRelationships, $0) }
    static let vocabulary = XMLVocabulary([pageSetup, sheetData, idName] + otherNames)

    private let pageSetupID = vocabulary.id(of: pageSetup)
    private let sheetDataID = vocabulary.id(of: sheetData)
    private let idID = vocabulary.id(of: idName)
    private let otherIDs = otherNames.compactMap { vocabulary.id(of: $0) }
    private let wanted: Set<String>

    /// `pageSetup` elements whose `r:id` is the key, in the main or the Strict namespace, anywhere in the sheet
    /// (`customSheetViews/customSheetView/pageSetup` too).
    private(set) var pageSetupMatches: [String: Int] = [:]
    /// Ids used by anything else.
    private(set) var usedElsewhere: Set<String> = []

    init(wanted: Set<String>) {
        self.wanted = wanted
    }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        // cells carry no references; the millions of elements of the data are not looked at
        if let sheetDataID, element.name == sheetDataID { return .skipChildren }
        let isPageSetup = pageSetupID != nil && element.name == pageSetupID
        if let idID, let value = element.attribute(idID), wanted.contains(value) {
            if isPageSetup { pageSetupMatches[value, default: 0] += 1 } else { usedElsewhere.insert(value) }
        }
        for name in otherIDs {
            if let value = element.attribute(name), wanted.contains(value) { usedElsewhere.insert(value) }
        }
        return .proceed
    }
}
