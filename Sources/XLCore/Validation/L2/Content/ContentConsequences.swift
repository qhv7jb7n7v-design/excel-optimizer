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
        for part in changed {
            if Task.isCancelled { throw CancellationError() }
            try check(part, &failures) { () throws(SheetFormError) in try ties(part) }
        }
        try check(source.workbook ?? .contentTypes, &failures) { () throws(SheetFormError) in
            try ContentLinks(fixes, books, source).failures(changed: changed)
        }
        try check(source.workbook ?? .contentTypes, &failures) { () throws(SheetFormError) in
            try ContentCells(fixes, source).failures(changed: changed)
        }
        try mentions(&failures)
        try check(source.workbook ?? .contentTypes, &failures) { () throws(SheetFormError) in
            try FrozenFormulas(source).failures(of: fixes)
        }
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

    // MARK: shared formulas and relationships

    /// Every group that had a main cell has one still; `r:id` in the part and `Id` in its list went together in the
    /// source, and they do in the copy. What was wrong before is not our doing, so the source is read only if something
    /// is wrong now: a sheet may be large.
    private func ties(_ part: PartName) throws(SheetFormError) -> [ContentL2Failure] {
        let owner: PartName
        if let owned = ContentBook.owner(of: part) {
            guard let owned, let known = source.part(owned.rawValue) else { return [] }
            owner = known
        } else {
            owner = part
        }
        let new = try PartTies.read(owner, books.copy, books.limits)
        let copy = ContentBook(books.copy, limits: books.limits)
        let known = Set(source.relationships(of: owner).map(\.id))
        let listed = Set(copy.relationships(of: owner).map(\.id))
        // somebody asks for it, but it is gone
        let isMissing = !new.ids.intersection(known).isSubset(of: listed)
        let unused = listed.subtracting(new.ids)
        guard isMissing || !unused.isEmpty || !new.orphans.isEmpty else { return [] }

        let old = try PartTies.read(owner, books.source, books.limits)
        var failures: [ContentL2Failure] = []
        // it leads to a part that is there, but nobody asks for it now
        if isMissing || !unused.isDisjoint(with: old.ids) {
            failures.append(ContentL2Failure(reason: .undeclared, part: owner))
        }
        if !new.orphans.isSubset(of: old.orphans) {
            failures.append(ContentL2Failure(reason: .orphanGroup, part: owner))
        }
        return failures
    }

    // MARK: old names

    private func mentions(_ failures: inout [ContentL2Failure]) throws(CancellationError) {
        let sheets = Dictionary(source.sheets.map { ($0.index, $0.name) }, uniquingKeysWith: { first, _ in first })
        var renamed: [(name: String, fix: ContentFix)] = []
        var localizing: FixID?
        var local: [UInt64] = []
        let defined =
            source.workbook.flatMap(source.root)?.children.first { $0.name == "definedNames" }?.children ?? []
        for fix in fixes {
            for edit in fix.edits {
                guard case .node(let path) = edit.site, path.count == 2 else { continue }
                if fix.kind == .longSheetName, path[1].name == "sheet", let name = sheets[path[1].index] {
                    renamed.append((name, fix))
                }
                if fix.kind == .nameWithoutSheet, edit.operation == .remove, path[0].name == "definedNames",
                    defined.indices.contains(path[1].index), let name = defined[path[1].index].attribute("name")
                {
                    local.append(RemovedNames.hash(of: name))
                    localizing = localizing ?? fix.id
                }
            }
        }
        guard !renamed.isEmpty || !local.isEmpty, let workbook = source.workbook else { return }
        let package = books.source.package(of: workbook)
        guard let types = try? PackageGraphBuilder.readContentTypes(package, limits: books.limits) else {
            failures.append(ContentL2Failure(reason: .unreadable, part: .contentTypes))
            return
        }
        let search = CopyMentions(
            source: books.source, copy: books.copy, workbook: workbook,
            graph: PackageGraphBuilder.build(package, contentTypes: types, limits: books.limits), limits: books.limits)

        if !renamed.isEmpty { try mentions(ofSheets: renamed, search, &failures) }
        if !local.isEmpty { try mentions(ofLocal: RemovedNames(local), search, localizing, &failures) }
    }

    private func mentions(
        ofSheets renamed: [(name: String, fix: ContentFix)], _ search: CopyMentions,
        _ failures: inout [ContentL2Failure]
    ) throws(CancellationError) {
        let old = OldNames(renamed.map(\.name))
        // each line speaks of its own name; "found nothing" is no warning
        let allowed = renamed.map { sheet in
            Set(sheet.fix.mentions.filter { $0.count > 0 }.map { Known(part: $0.part.asciiLowercased, kind: $0.kind) })
        }
        for part in books.copy.index.parts {
            if Task.isCancelled { throw CancellationError() }
            try check(part, &failures) { () throws(SheetFormError) in
                var found: Set<FoundName> = []
                switch try search.search(part, for: old.texts.flatMap(\.self)) {
                case .nothing: break
                case .searched(let isThere, let kind):
                    for (index, texts) in old.texts.enumerated() where isThere {
                        guard case .searched(let isThere, _) = try search.search(part, for: texts), isThere else {
                            continue
                        }
                        found.insert(FoundName(name: index, kind: kind))
                    }
                case .markup, .relationships:
                    let reader = SheetNameReader(old, isRelationships: part.relationshipsSource != nil)
                    try reader.read(try search.open(part, in: books.copy), books.limits)
                    found = reader.found
                }
                let unknown = found.filter { one in
                    one.kind.map { !allowed[one.name].contains(Known(part: part.asciiLowercased, kind: $0)) } ?? true
                }
                return Set(unknown.map { renamed[$0.name].fix.id }).sorted().map {
                    ContentL2Failure(reason: .forgottenMention, part: part, culprit: $0)
                }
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

/// The person was told of this kind of mention in this part.
private struct Known: Hashable {
    let part: String
    let kind: ContentMention.Kind
}

/// The old name with this number stands in a part. `kind` nil: where nobody expects it.
private struct FoundName: Hashable {
    let name: Int
    let kind: ContentMention.Kind?
}

/// The names sheets had, in the ways they may be written.
struct OldNames {
    /// Of every name, by `L2Fold`; with doubled apostrophes too.
    let texts: [[String]]
    /// The numbers of the names, in the order of the search.
    private let owners: [Int]
    private let search: SubstringSearch
    private let shortest: Int

    init(_ names: [String]) {
        texts = names.map { name in
            Array(
                Set(
                    [name, WrittenText.decoded(name)].flatMap { name in
                        [L2Fold.of(name), L2Fold.of(name.replacing("'", with: "''"))]
                    }))
        }
        owners = texts.enumerated().flatMap { index, own in own.map { _ in index } }
        let all = texts.flatMap(\.self)
        search = SubstringSearch(all)
        // folding makes a text shorter or longer, never by half
        shortest = (all.map(\.utf8.count).min() ?? 0) / 2
    }

    /// Which of them are in the text.
    func names(in text: String) -> Set<Int> {
        guard text.utf8.count >= shortest else { return [] }
        var names: Set<Int> = []
        for text in Set([text, WrittenText.decoded(text)]) {
            var search = search
            // whoever cancelled the task does not read the answer
            guard search.look(in: Array(L2Fold.of(text).utf8)) else { return Set(owners) }
            for (index, isFound) in search.found.enumerated() where isFound { names.insert(owners[index]) }
        }
        return names
    }

    func areIn(_ text: String) -> Bool { !names(in: text).isEmpty }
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
    private(set) var found: Set<FoundName> = []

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
        add(value, kind)
        add(ContentBook.decoded(value), kind)
    }

    private func add(_ text: String, _ kind: ContentMention.Kind?) {
        for name in names.names(in: text) { found.insert(FoundName(name: name, kind: kind)) }
    }

    private func look(_ text: String, _ place: Place) {
        guard place != .words || kind != nil, names.areIn(text) else { return }
        guard kind == nil, place == .formula else {
            add(text, kind)
            return
        }
        var rest = ""
        for piece in WrittenFormula(text).pieces {
            switch piece.kind {
            case .text: add(piece.string, .formulaText)
            case .sheet:
                // `[1]Old!A1` is a sheet of another workbook, `[0]` is this one
                let book = WrittenFormula.sheet(piece)?.book
                if book == nil || book == "[0]" { add(piece.string, nil) }
            case .bracket:
                // a column of a table may have the same name; an array holds texts
                if piece.bytes.first == UInt8(ascii: "{") { add(piece.string, .formulaText) }
            case .word: rest += names.areIn(piece.string) ? " " : piece.string  // the name of a range or a table
            case .error, .other: rest += piece.string
            }
        }
        add(rest, nil)
    }
}

/// What in a part holds on to something else: its shared formulas and the values of all attributes of `r:`.
private final class PartTies: XMLEventHandler {
    private static let formula = XMLName(.spreadsheetML, "f")
    private static let names = ["t", "si", "ref"].map { XMLName(nil, $0) }
    private static let vocabulary = XMLVocabulary([formula] + names)
    private static let formulaID = vocabulary.id(of: formula)
    private static let nameIDs = names.map(vocabulary.id(of:))

    private(set) var ids: Set<String> = []
    private var used: Set<String> = []
    private var owned: Set<String> = []
    /// The groups without a main cell.
    var orphans: Set<String> { used.subtracting(owned) }

    static func read(_ part: PartName, _ package: L2Package, _ limits: ReadLimits) throws(SheetFormError) -> PartTies {
        let ties = PartTies()
        do throws(PartReadError) {
            let stream = try package.stream(part)
            let summary = try XMLReader(vocabulary: vocabulary, limits: limits).parse(stream, handler: ties)
            if summary.cancelled { throw .missing }
        } catch {
            if Task.isCancelled { throw .cancelled }
            throw .unreadable(row: nil)
        }
        return ties
    }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        guard element.attributeCount > 0 else { return .proceed }
        for attribute in element.attributes(in: .officeRelationships) { ids.insert(attribute.value) }
        guard element.name != nil, element.name == Self.formulaID,
            Self.nameIDs[0].flatMap({ element.attribute($0) }) == "shared"
        else { return .proceed }
        let group = Self.nameIDs[1].flatMap { element.attribute($0) } ?? ""
        // the main cell says what cells the group has; the others need not
        if Self.nameIDs[2].map({ element.hasAttribute($0) }) == true { owned.insert(group) }
        used.insert(group)
        return .proceed
    }
}
