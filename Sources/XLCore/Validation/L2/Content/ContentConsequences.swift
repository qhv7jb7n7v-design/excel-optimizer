import XLPackage

/// What a module can forget and then not have on its list either (design 7.1, section 5; ADR-0015, item 4): the old
/// name of a sheet left somewhere in the copy, cells of a shared formula without their main cell, a relationship that
/// nothing uses any more or that is missing. The list of fixes says nothing of them, so the copy is searched, all of
/// its parts, the unchanged ones too.
struct ContentConsequences {
    private let fixes: [ContentFix]
    private let books: PairedBooks
    private let source: ContentBook
    private let changed: [PartName]

    init(_ fixes: [ContentFix], _ books: PairedBooks, _ source: ContentBook, changed: [PartName]) {
        self.fixes = fixes
        self.books = books
        self.source = source
        self.changed = changed
    }

    func failures() async throws(CancellationError) -> [ContentL2Failure] {
        var failures: [ContentL2Failure] = []
        let worksheets = Set(source.worksheets.map(\.asciiLowercased))
        for part in changed {
            if Task.isCancelled { throw CancellationError() }
            if worksheets.contains(part.asciiLowercased) {
                try check(part, &failures) { () throws(SheetFormError) in try orphans(part) }
            }
            try check(part, &failures) { () throws(SheetFormError) in try relationships(part) }
        }
        try mentions(&failures)
        return failures
    }

    private func check(
        _ part: PartName, _ failures: inout [ContentL2Failure],
        _ body: () throws(SheetFormError) -> [ContentL2Failure]
    ) throws(CancellationError) {
        do throws(SheetFormError) {
            failures += try body()
        } catch {
            if case .cancelled = error { throw CancellationError() }
            failures.append(ContentL2Failure(reason: .unreadable, part: part))
        }
    }

    // MARK: shared formulas

    /// A group that had a main cell has one still. What was an orphan before is not our doing.
    private func orphans(_ part: PartName) throws(SheetFormError) -> [ContentL2Failure] {
        let new = try SharedGroups.read(part, books.copy, books.limits)
        guard !new.isEmpty else { return [] }
        let old = try SharedGroups.read(part, books.source, books.limits)
        return new.isSubset(of: old) ? [] : [ContentL2Failure(reason: .orphanGroup, part: part)]
    }

    // MARK: relationships

    /// `r:id` in the part and `Id` in its list went together in the source; they do in the copy.
    private func relationships(_ part: PartName) throws(SheetFormError) -> [ContentL2Failure] {
        let owner: PartName
        if let owned = ContentBook.owner(of: part) {
            guard let owned, let known = source.part(owned.rawValue) else { return [] }
            owner = known
        } else {
            owner = part
        }
        let copy = ContentBook(books.copy, limits: books.limits)
        let known = Set(source.relationships(of: owner).map(\.id))
        guard !known.isEmpty else { return [] }
        let listed = Set(copy.relationships(of: owner).map(\.id))
        let used = try RelationshipUses.read(owner, books.source, books.limits)
        let stillUsed = try RelationshipUses.read(owner, books.copy, books.limits)
        // it leads to a part that is there, but nobody asks for it now
        let isLeft = !used.intersection(listed).isSubset(of: stillUsed)
        // somebody asks for it, but it is gone
        let isMissing = !stillUsed.intersection(known).isSubset(of: listed)
        return isLeft || isMissing ? [ContentL2Failure(reason: .undeclared, part: owner)] : []
    }

    // MARK: old names

    private func mentions(_ failures: inout [ContentL2Failure]) throws(CancellationError) {
        let sheets = Dictionary(source.sheets.map { ($0.index, $0.name) }, uniquingKeysWith: { first, _ in first })
        var names: [String] = []
        var (renaming, localizing): (FixID?, FixID?) = (nil, nil)
        var local: [UInt64] = []
        for fix in fixes {
            for edit in fix.edits {
                guard case .node(let path) = edit.site, path.count == 2 else { continue }
                if fix.kind == .longSheetName, path[1].name == "sheet", let name = sheets[path[1].index] {
                    names.append(name)
                    renaming = renaming ?? fix.id
                }
                if fix.kind == .nameWithoutSheet, edit.operation == .remove, let workbook = source.workbook,
                    let list = source.root(workbook)?.children, list.indices.contains(path[0].index),
                    list[path[0].index].children.indices.contains(path[1].index),
                    let name = list[path[0].index].children[path[1].index].attribute("name")
                {
                    local.append(RemovedNames.hash(of: name))
                    localizing = localizing ?? fix.id
                }
            }
        }
        guard !names.isEmpty || !local.isEmpty, let workbook = source.workbook else { return }
        let package = books.source.package(of: workbook)
        guard let types = try? PackageGraphBuilder.readContentTypes(package, limits: books.limits) else {
            failures.append(ContentL2Failure(reason: .unreadable, part: .contentTypes))
            return
        }
        let search = CopyMentions(
            source: books.source, copy: books.copy, workbook: workbook,
            graph: PackageGraphBuilder.build(package, contentTypes: types, limits: books.limits), limits: books.limits)

        if !names.isEmpty { try mentions(ofSheets: names, search, renaming, &failures) }
        if !local.isEmpty { try mentions(ofLocal: RemovedNames(local), search, localizing, &failures) }
    }

    private func mentions(
        ofSheets names: [String], _ search: CopyMentions, _ culprit: FixID?, _ failures: inout [ContentL2Failure]
    ) throws(CancellationError) {
        let allowed = Dictionary(
            fixes.flatMap(\.mentions).map { ($0.part.asciiLowercased, Set([$0.kind])) },
            uniquingKeysWith: { $0.union($1) })
        let old = OldNames(names)
        for part in books.copy.index.parts {
            if Task.isCancelled { throw CancellationError() }
            try check(part, &failures) { () throws(SheetFormError) in
                var found: Set<ContentMention.Kind?> = []
                switch try search.search(part, for: old.texts) {
                case .nothing: break
                case .searched(let isThere, let kind): if isThere { found = [kind] }
                case .markup, .relationships:
                    let reader = SheetNameReader(old, isRelationships: part.relationshipsSource != nil)
                    try reader.read(try search.open(part, in: books.copy), books.limits)
                    found = reader.found
                }
                let isKnown = found.allSatisfy { kind in
                    kind.map { allowed[part.asciiLowercased]?.contains($0) == true } ?? false
                }
                return isKnown ? [] : [ContentL2Failure(reason: .forgottenMention, part: part, culprit: culprit)]
            }
        }
    }

    /// A name that every sheet has now for itself means one thing on a sheet, and nobody knows what in another name, a
    /// macro or a chart sheet.
    private func mentions(
        ofLocal names: RemovedNames, _ search: CopyMentions, _ culprit: FixID?, _ failures: inout [ContentL2Failure]
    ) throws(CancellationError) {
        let worksheets = Set(source.worksheets.map(\.asciiLowercased))
        for part in books.copy.index.parts where !worksheets.contains(part.asciiLowercased) {
            if Task.isCancelled { throw CancellationError() }
            try check(part, &failures) { () throws(SheetFormError) in
                let reading = try search.read(part, names: names, targets: nil, positions: [], limit: 1)
                guard case .read(let found, _) = reading else {
                    return [ContentL2Failure(reason: .unreadable, part: part, culprit: culprit)]
                }
                return found.isEmpty
                    ? [] : [ContentL2Failure(reason: .forgottenMention, part: part, culprit: culprit)]
            }
        }
    }
}

/// The names sheets had, in the ways they may be written.
struct OldNames {
    /// By `L2Fold`; with doubled apostrophes too.
    let texts: [String]
    private let search: SubstringSearch
    private let shortest: Int

    init(_ names: [String]) {
        texts = Array(
            Set(
                names.flatMap { name in [name, WrittenText.decoded(name)] }.flatMap { name in
                    [L2Fold.of(name), L2Fold.of(name.replacing("'", with: "''"))]
                }))
        search = SubstringSearch(texts)
        // folding makes a text shorter or longer, never by half
        shortest = (texts.map(\.utf8.count).min() ?? 0) / 2
    }

    func areIn(_ text: String) -> Bool {
        guard text.utf8.count >= shortest else { return false }
        return [text, WrittenText.decoded(text)].contains { text in
            var search = search
            // whoever cancelled the task does not read the answer
            return !search.look(in: Array(L2Fold.of(text).utf8)) || search.found.contains(true)
        }
    }
}

/// Looks for the old name in every attribute and every text of a part. Known are the places where a person writes words
/// and those of formulas; in any other place the name is a reference nobody has corrected.
private final class SheetNameReader: XMLEventHandler {
    private enum Place {
        case words, formula, unknown
    }

    /// Nothing in a part with this root leads to a sheet of this workbook.
    private static let wordRoots: [XMLName] =
        ["sst", "styleSheet", "comments", "pivotCacheRecords", "externalLink"].map { XMLName(.spreadsheetML, $0) }
        + [
            XMLName(.drawingML, "theme"), XMLName(.threadedComments, "ThreadedComments"),
            XMLName(.threadedComments, "personList"), XMLName(.coreProperties, "coreProperties"),
        ]
    private static let connections = XMLName(.spreadsheetML, "connections")
    private static let properties = XMLName(.extendedProperties, "Properties")
    /// Values of cells, of charts and of pivot tables, texts of shapes, headers.
    private static let words: [XMLName] =
        [
            "v", "t", "oddHeader", "oddFooter", "evenHeader", "evenFooter", "firstHeader", "firstFooter",
        ].map { XMLName(.spreadsheetML, $0) }
        + [XMLName(.chart, "v"), XMLName(.chartEx, "v"), XMLName(.chartEx, "pt"), XMLName(.drawingML, "t")]
        + ["lpwstr", "lpstr", "bstr"].map { XMLName(.docPropsVTypes, $0) }
        // the text of a note in VML is HTML
        + ["div", "font", "span", "b", "i", "u", "p"].map { XMLName(nil, $0) }
    /// `sheet` is of the workbook, `worksheetSource` and its kind say `sheet` in an attribute of their own.
    private static let wordAttributes: Set<String> = [
        "name", "descr", "title", "display", "tooltip", "prompt", "promptTitle", "error", "errorTitle", "caption",
        "rowHeaderCaption", "colHeaderCaption", "dataCaption", "grandTotalCaption", "errorCaption", "missingCaption",
        "subtotalCaption", "uniqueName", "displayName", "text", "comment", "description", "formatCode",
        "totalsRowLabel", "alt", "string", "userName", "author",
    ]
    private static let sheet = XMLName(.spreadsheetML, "sheet")
    private static let value = XMLName(.spreadsheetML, "s")
    private static let formulaAttributes = Set(L2Places.attributes.map(\.localName) + ["val"])
    private static let vocabulary = XMLVocabulary(
        wordRoots + [connections, properties, sheet, value] + words + L2Places.texts)
    private static let wordRootIDs = Set(wordRoots.compactMap(vocabulary.id(of:)))
    private static let wordIDs = Set(words.compactMap(vocabulary.id(of:)))
    private static let places = L2Places.Lookup(vocabulary)

    private let names: OldNames
    private let isRelationships: Bool
    private var place: [Place] = []
    /// All that is found in this part is of this kind.
    private var kind: ContentMention.Kind?
    private(set) var found: Set<ContentMention.Kind?> = []

    init(_ names: OldNames, isRelationships: Bool) {
        self.names = names
        self.isRelationships = isRelationships
    }

    func read(_ source: any ByteSource, _ limits: ReadLimits) throws(SheetFormError) {
        do throws(PartReadError) {
            let summary = try XMLReader(vocabulary: Self.vocabulary, limits: limits).parse(source, handler: self)
            if summary.cancelled { throw .missing }
        } catch {
            if Task.isCancelled { throw .cancelled }
            throw .unreadable(row: nil)
        }
    }

    var wantsTextRuns: Bool { place.last != .words || kind != nil }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        if element.depth == 0, let name = element.name {
            if Self.wordRootIDs.contains(name) { return .stop }
            if name == Self.vocabulary.id(of: Self.connections) { kind = .connection }
            if name == Self.vocabulary.id(of: Self.properties) { kind = .documentProperties }
        }
        place.removeLast(max(place.count - element.depth, 0))
        place.append(
            Self.places.isText(element.name)
                ? .formula : element.name.map(Self.wordIDs.contains) == true ? .words : .unknown)
        guard element.attributeCount > 0 else { return .proceed }
        if isRelationships {
            element.forEachNamedAttribute { name, _, value in lookAtLink(name, value) }
            return .proceed
        }
        let isSheet = element.name != nil && element.name == Self.vocabulary.id(of: Self.sheet)
        let isValue = element.name != nil && element.name == Self.vocabulary.id(of: Self.value)
        element.forEachNamedAttribute { name, _, value in
            if isValue && name == "v" || !isSheet && Self.wordAttributes.contains(name) { return }
            look(value, Self.formulaAttributes.contains(name) ? .formula : .unknown)
        }
        return .proceed
    }

    func end(_ name: XMLNameID?, depth: Int) -> XMLDirective {
        place.removeLast(max(place.count - depth, 0))
        return .proceed
    }

    func textRun(_ value: String, depth: Int) -> XMLDirective {
        if let place = place.last { look(value, place) }
        return .proceed
    }

    /// `#'Old'!A1` is a place in this workbook; the address of another file is not our business.
    private func lookAtLink(_ name: String, _ value: String) {
        guard name == "Target", value.utf8.first == UInt8(ascii: "#") else { return }
        if names.areIn(value) || names.areIn(ContentBook.decoded(value)) { found.insert(kind) }
    }

    private func look(_ text: String, _ place: Place) {
        guard place != .words || kind != nil, names.areIn(text) else { return }
        guard kind == nil, place == .formula else {
            found.insert(kind)
            return
        }
        var rest = ""
        for piece in WrittenFormula(text).pieces {
            switch piece.kind {
            case .text: if names.areIn(piece.string) { found.insert(.formulaText) }
            case .sheet:
                // `[1]Old!A1` is a sheet of another workbook, `[0]` is this one
                let book = WrittenFormula.sheet(piece)?.book
                if book == nil || book == "[0]", names.areIn(piece.string) { found.insert(nil) }
            case .bracket:
                // a column of a table may have the same name; an array holds texts
                if piece.bytes.first == UInt8(ascii: "{"), names.areIn(piece.string) { found.insert(.formulaText) }
            case .word: rest += names.areIn(piece.string) ? " " : piece.string  // the name of a range or a table
            case .error, .other: rest += piece.string
            }
        }
        if names.areIn(rest) { found.insert(nil) }
    }
}

/// The groups of shared formulas of a sheet that have no main cell.
private final class SharedGroups: XMLEventHandler {
    private static let formula = XMLName(.spreadsheetML, "f")
    private static let names = ["t", "si", "ref"].map { XMLName(nil, $0) }
    private static let vocabulary = XMLVocabulary([formula] + names)
    private static let formulaID = vocabulary.id(of: formula)
    private static let ids = names.map(vocabulary.id(of:))

    private var used: Set<String> = []
    private var owned: Set<String> = []

    static func read(_ part: PartName, _ package: L2Package, _ limits: ReadLimits) throws(SheetFormError) -> Set<String>
    {
        let groups = SharedGroups()
        do throws(PartReadError) {
            let stream = try package.stream(part)
            let summary = try XMLReader(vocabulary: vocabulary, limits: limits).parse(stream, handler: groups)
            if summary.cancelled { throw .missing }
        } catch {
            if Task.isCancelled { throw .cancelled }
            throw .unreadable(row: nil)
        }
        return groups.used.subtracting(groups.owned)
    }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        guard element.name != nil, element.name == Self.formulaID, element.attributeCount > 0,
            Self.ids[0].flatMap({ element.attribute($0) }) == "shared"
        else { return .proceed }
        let group = Self.ids[1].flatMap { element.attribute($0) } ?? ""
        // the main cell says what cells the group has; the others need not
        if Self.ids[2].map({ element.hasAttribute($0) }) == true { owned.insert(group) }
        used.insert(group)
        return .proceed
    }
}

/// The values of all attributes of `r:` in a part.
private final class RelationshipUses: XMLEventHandler {
    private var ids: Set<String> = []

    static func read(_ part: PartName, _ package: L2Package, _ limits: ReadLimits) throws(SheetFormError) -> Set<String>
    {
        let uses = RelationshipUses()
        do throws(PartReadError) {
            let summary = try XMLReader(vocabulary: XMLVocabulary([]), limits: limits).parse(
                try package.stream(part), handler: uses)
            if summary.cancelled { throw .missing }
        } catch {
            if Task.isCancelled { throw .cancelled }
            throw .unreadable(row: nil)
        }
        return uses.ids
    }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        for attribute in element.attributes(in: .officeRelationships) { ids.insert(attribute.value) }
        return .proceed
    }
}
