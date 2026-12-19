// META-001 — who in a sheet refers to a printer-settings relationship (techcard META-001 §2.2, item 4).

/// Every use of the given relationship ids in a sheet or chart sheet: the `r:id` of a `pageSetup` (the one use
/// that may be cut) and any other attribute in the relationships namespace (which forbids the deletion).
///
/// The namespace is what counts, never the prefix and never the local name: `XMLStartElement.attributes(in:)`
/// gives every attribute of the namespace, so a use under a name nobody listed is seen here and by L1 alike.
final class PrinterSettingsReferences: XMLEventHandler {
    private static let pageSetup = XMLName(.spreadsheetML, "pageSetup")
    private static let sheetData = XMLName(.spreadsheetML, "sheetData")
    static let vocabulary = XMLVocabulary([pageSetup, sheetData])

    private let pageSetupID = vocabulary.id(of: pageSetup)
    private let sheetDataID = vocabulary.id(of: sheetData)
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
        for (localName, value) in element.attributes(in: .officeRelationships) where wanted.contains(value) {
            if isPageSetup && localName == "id" {
                pageSetupMatches[value, default: 0] += 1
            } else {
                usedElsewhere.insert(value)
            }
        }
        return .proceed
    }
}
