import XLPackage

/// Whether what the list calls corrected is found in the copy (ADR-0015, item 4): by an id that is not empty and no
/// other relationship has, in a part that is there and is what the relationship says. The copy alone is asked, so it
/// does not matter which edit was to do it.
struct ContentLinks {
    private let fixes: [ContentFix]
    private let books: PairedBooks
    private let source: ContentBook
    private let copy: ContentBook

    init(_ fixes: [ContentFix], _ books: PairedBooks, _ source: ContentBook) {
        self.fixes = fixes
        self.books = books
        self.source = source
        copy = ContentBook(books.copy, limits: books.limits)
    }

    func failures(changed: [PartName]) throws(SheetFormError) -> [ContentL2Failure] {
        var failures: [ContentL2Failure] = []
        for part in changed {
            guard let owner = ContentBook.owner(of: part) else { continue }
            if try !isSound(owner) { failures.append(ContentL2Failure(reason: .undeclared, part: part)) }
        }
        for fix in fixes where fix.kind == .lostSheetLink {
            if try !isBack() {
                failures.append(ContentL2Failure(reason: .otherText, part: fix.edits.first?.part, culprit: fix.id))
            }
        }
        return failures
    }

    /// Every sheet the workbook had lost is found in the copy.
    private func isBack() throws(SheetFormError) -> Bool {
        let lost = source.sheets.filter { $0.part == nil }
        guard !lost.isEmpty, let workbook = copy.workbook else { return false }
        let links = copy.relationships(of: workbook)
        for sheet in lost {
            guard let id = copy.sheets.first(where: { $0.index == sheet.index })?.relationship, !id.isEmpty else {
                return false
            }
            let own = links.filter { $0.id == id }
            guard own.count == 1, own[0].kind == "worksheet", let part = own[0].part, copy.worksheets.contains(part),
                links.count(where: { $0.part == part }) == 1, try leads(own[0])
            else { return false }
        }
        return true
    }

    /// A changed list of relationships: each has an id of its own, and those that are new or changed lead somewhere.
    private func isSound(_ owner: PartName?) throws(SheetFormError) -> Bool {
        let links = copy.relationships(of: owner)
        guard !links.contains(where: \.id.isEmpty), Set(links.map(\.id)).count == links.count else { return false }
        let old = source.relationships(of: owner)
        for link in links {
            let isOld = old.contains {
                $0.id == link.id && $0.type == link.type && $0.target == link.target && $0.isExternal == link.isExternal
            }
            // `#'Sheet'!A1` is a place in the workbook
            if isOld || link.isExternal || link.target.hasPrefix("#") { continue }
            if try !leads(link) { return false }
        }
        return true
    }

    // MARK: the part

    private static let roots: [Substring: XMLName] = [
        "worksheet": XMLName(.spreadsheetML, "worksheet"), "chartsheet": XMLName(.spreadsheetML, "chartsheet"),
        "dialogsheet": XMLName(.spreadsheetML, "dialogsheet"), "styles": XMLName(.spreadsheetML, "styleSheet"),
        "sharedStrings": XMLName(.spreadsheetML, "sst"), "theme": XMLName(.drawingML, "theme"),
        "table": XMLName(.spreadsheetML, "table"), "comments": XMLName(.spreadsheetML, "comments"),
        "drawing": XMLName(.spreadsheetDrawing, "wsDr"), "chart": XMLName(.chart, "chartSpace"),
        "externalLink": XMLName(.spreadsheetML, "externalLink"),
        "pivotTable": XMLName(.spreadsheetML, "pivotTableDefinition"),
        "pivotCacheDefinition": XMLName(.spreadsheetML, "pivotCacheDefinition"),
        "pivotCacheRecords": XMLName(.spreadsheetML, "pivotCacheRecords"),
    ]

    /// The part is there, and its first element is what the relationship says; of any other kind the part alone.
    private func leads(_ link: ContentBook.Relationship) throws(SheetFormError) -> Bool {
        guard let part = link.part else { return false }
        guard let root = Self.roots[link.kind] else { return true }
        let reader = FirstElement(root)
        do throws(PartReadError) {
            _ = try XMLReader(vocabulary: reader.vocabulary, limits: books.limits)
                .parse(try books.copy.stream(part), handler: reader)
        } catch {
            if Task.isCancelled { throw .cancelled }
            return false
        }
        return reader.isFound
    }
}

private final class FirstElement: XMLEventHandler {
    let vocabulary: XMLVocabulary
    private(set) var isFound = false

    init(_ name: XMLName) { vocabulary = XMLVocabulary([name]) }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        isFound = element.name != nil
        return .stop
    }
}
