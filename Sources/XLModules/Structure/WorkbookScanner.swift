import Foundation

/// The main part of an XML workbook without `<sheets>`, which Preflight already read (`context.sheets`).
enum WorkbookScanner {
    struct Content: Sendable {
        var codeName: String?
        var pivotCaches: [PivotCacheEntry] = []
        var externalReferences: [String] = []  // r:id
        var definedNames = DefinedNameCounts()
        var localSheetIdsOutOfRange = 0
    }

    struct PivotCacheEntry: Sendable, Equatable {
        let cacheId: UInt32?
        let relationshipId: String?
    }

    private struct Definition {
        let name: String
        let localSheetId: String?
        let hidden: Bool
    }

    private struct NameKey: Hashable {
        let localSheetId: String?
        let folded: [UInt8]  // names are compared without case
    }

    private static let sheets = XMLName(.spreadsheetML, "sheets")
    private static let workbookPr = XMLName(.spreadsheetML, "workbookPr")
    private static let definedName = XMLName(.spreadsheetML, "definedName")
    private static let pivotCache = XMLName(.spreadsheetML, "pivotCache")
    private static let externalReference = XMLName(.spreadsheetML, "externalReference")
    private static let codeName = XMLName(nil, "codeName")
    private static let name = XMLName(nil, "name")
    private static let localSheetId = XMLName(nil, "localSheetId")
    private static let hidden = XMLName(nil, "hidden")
    private static let cacheId = XMLName(nil, "cacheId")
    private static let relationshipId = XMLName(.officeRelationships, "id")
    private static let names = Names([
        sheets, workbookPr, definedName, pivotCache, externalReference, codeName, name, localSheetId, hidden,
        cacheId, relationshipId,
    ])

    /// `sheetCount` bounds `localSheetId`, an index into `<sheets>` (ECMA-376 Part 1 §18.2.5). Of the defined
    /// names the report has counters only, but each distinct name is held to find repeats, up to `maxNames`:
    /// a workbook may hold more than a hundred thousand of them.
    static func scan(
        _ source: some ByteSource, sheetCount: Int, limits: ReadLimits,
        maxList: Kept = KeptLimits.workbookList, maxNames: Kept = KeptLimits.definedNames
    ) throws -> Scanned<Content> {
        var content = Content()
        var caches = Kept()
        var references = Kept()
        var held = Kept()
        var isOverLimit = false
        var open: Definition?
        var seen: Set<NameKey> = []

        func count(_ definition: Definition, text: String) {
            let builtIn = definition.name.lowercased().hasPrefix("_xlnm.")
            var totals = content.definedNames
            totals.total += 1
            if builtIn { totals.builtIn += 1 }
            if definition.hidden, !builtIn { totals.hidden += 1 }
            if NameBody.holdsRefError(text, whole: true) { totals.textContainsRefError += 1 }
            if let local = definition.localSheetId {
                totals.local += 1
                if XMLValues.uint32(local).map({ Int($0) >= sheetCount }) ?? true {
                    content.localSheetIdsOutOfRange += 1
                }
            }
            let folded = definition.name.folding(options: .caseInsensitive, locale: nil)
            if !seen.insert(NameKey(localSheetId: definition.localSheetId, folded: Array(folded.utf8))).inserted {
                totals.duplicates += 1
            } else {
                held.add(Kept(items: 1, bytes: folded.utf8.count + (definition.localSheetId?.utf8.count ?? 0)))
                if held.exceeds(maxNames) { isOverLimit = true }
            }
            content.definedNames = totals
        }

        let handler = ElementStream(vocabulary: names.vocabulary) { depth, element in
            guard let found = element.name else { return .proceed }
            if depth == 1 {
                if found == names[sheets] { return .skipChildren }
                if found == names[workbookPr] { content.codeName = names.text(codeName, of: element) }
            } else if depth == 2 {
                if isOverLimit { return .stop }
                if found == names[pivotCache] {
                    let id = names.attribute(relationshipId, of: element)
                    caches.add(id ?? "")
                    if caches.exceeds(maxList) { return .stop }
                    content.pivotCaches.append(
                        PivotCacheEntry(
                            cacheId: names.attribute(cacheId, of: element).flatMap(XMLValues.uint32),
                            relationshipId: id))
                } else if found == names[externalReference] {
                    if let id = names.attribute(relationshipId, of: element) {
                        references.add(id)
                        if references.exceeds(maxList) { return .stop }
                        content.externalReferences.append(id)
                    }
                } else if found == names[definedName] {
                    open = Definition(
                        name: names.attribute(name, of: element) ?? "",
                        localSheetId: names.attribute(localSheetId, of: element),
                        hidden: names.attribute(hidden, of: element).flatMap(XMLValues.boolean) ?? false)
                    return .collectText
                }
            }
            return .proceed
        } onText: { text in
            if let definition = open { count(definition, text: text) }
            open = nil
        }
        let summary = try readXML(source, vocabulary: names.vocabulary, limits: limits, handler: handler)
        if isOverLimit || caches.exceeds(maxList) || references.exceeds(maxList) {
            throw PartReadError.limitExceeded(.items)
        }
        return Scanned(value: content, conformance: summary.rootConformance)
    }
}
