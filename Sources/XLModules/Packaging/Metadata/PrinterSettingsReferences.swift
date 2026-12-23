// META-001 — who in a sheet refers to a printer-settings relationship (techcard META-001 §2.2, item 4).

/// Every use of the given relationship ids in a sheet or chart sheet: the `r:id` of a `pageSetup` (the one use
/// that may be cut) and any other attribute in the relationships namespace (which forbids the deletion).
///
/// The namespace is what counts, never the prefix and never the local name: `XMLStartElement.attributes(in:)`
/// gives every attribute of the namespace, so a use under a name nobody listed is seen here and by L1 alike.
final class PrinterSettingsReferences: XMLEventHandler {
    private static let pageSetup = XMLName(.spreadsheetML, "pageSetup")
    private static let sheetData = XMLName(.spreadsheetML, "sheetData")
    private static let id = XMLName(.officeRelationships, "id")
    static let vocabulary = XMLVocabulary([pageSetup, sheetData, id])
    /// For `XMLTagWalk`.
    static let elements = [pageSetup]
    static let detailed = [pageSetup]

    private let pageSetupID = vocabulary.id(of: pageSetup)
    private let sheetDataID = vocabulary.id(of: sheetData)
    private let attributeID = vocabulary.id(of: id)
    private let wanted: Set<String>

    /// `pageSetup` elements whose `r:id` is the key, in the main or the Strict namespace, anywhere in the sheet
    /// (`customSheetViews/customSheetView/pageSetup` too).
    private(set) var pageSetupMatches: [String: Int] = [:]
    /// Ids used by anything else.
    private(set) var usedElsewhere: Set<String> = []
    /// The depth of `sheetData` while the walk is inside it.
    private var dataDepth: Int?

    init(wanted: Set<String>) {
        self.wanted = wanted
    }

    /// The `r:id` of a `pageSetup` that names one of the wanted relationships.
    func cutAttribute(of element: borrowing XMLStartElement) -> XMLNameID? {
        guard pageSetupID != nil, element.name == pageSetupID, let attributeID,
            let value = element.attribute(attributeID), wanted.contains(value)
        else { return nil }
        return attributeID
    }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        // cells should carry no references, but one that does would be left without its relationship. A `pageSetup`
        // in there is no page setup: the cells are not ours to edit
        if let depth = dataDepth, element.depth <= depth { dataDepth = nil }
        if dataDepth == nil, let sheetDataID, element.name == sheetDataID { dataDepth = element.depth }
        for (localName, value) in element.attributes(in: .officeRelationships) where wanted.contains(value) {
            if dataDepth == nil && pageSetupID != nil && element.name == pageSetupID && localName == "id" {
                pageSetupMatches[value, default: 0] += 1
            } else {
                usedElsewhere.insert(value)
            }
        }
        return .proceed
    }
}

/// The same, and whether the write will find every `r:id` it has to cut: the walk fails if it will not.
final class PrinterSettingsWalk: XMLTagHandler {
    let references: PrinterSettingsReferences

    init(_ references: PrinterSettingsReferences) {
        self.references = references
    }

    func start(_ element: borrowing XMLStartElement, _ tag: XMLTagSpan, _ window: XMLTagWindow) -> XMLDirective {
        if let id = references.cutAttribute(of: element) { _ = window.attribute(id, of: element, tag) }
        return references.start(element)
    }
}
