import XLPackage

/// The lines the person read against the workbooks: every fix names its place, all of it, and shows the text that was
/// there and the one that is there now (design 7.1, section 5; ADR-0015, item 4). A loss of a formula or of data is
/// proven by nothing but this: the person saw it. Place and texts are worked out from the edits and the source; the
/// line itself is only compared with them.
final class ContentLines {
    /// What the line may show. Which kinds have a text and which say it all by themselves is the matter of the card.
    struct Text {
        /// All of them true, the first one is what the file says.
        fileprivate let truths: [String]
        /// The line has to show it.
        fileprivate let isNeeded: Bool
        fileprivate var isTrue: (String) -> Bool = { _ in false }

        /// The kind says it all.
        static var nothing: Text { Text(truths: [], isNeeded: false) }

        static func shown(_ text: String?, or isTrue: @escaping (String) -> Bool = { _ in false }) -> Text {
            guard let text else { return .nothing }
            let short = WrittenText.trimmed(text)
            return Text(truths: [text, short], isNeeded: !short.isEmpty, isTrue: isTrue)
        }

        /// The kind says enough, but the text does no harm.
        static func known(_ text: String?) -> Text { Text(truths: text.map { [$0] } ?? [], isNeeded: false) }

        /// As the file writes a name, and as a person reads it.
        static func name(_ text: String) -> Text { Text(truths: [text, WrittenText.decoded(text)], isNeeded: true) }

        fileprivate func isSaid(by shown: SensitiveText?) -> Bool {
            guard let shown else { return !isNeeded }
            // an attribute that is not there is shown as nothing
            if truths.isEmpty, !isNeeded, shown.value.isEmpty { return true }
            return truths.contains { isSameText($0, shown.value) } || isTrue(shown.value)
        }
    }

    /// One place a person can look for.
    private enum Spot: Hashable {
        /// The numbers of cells differ if areas of one list overlap: that list has no single number.
        case cells(sheet: Int, CellArea, ClosedRange<Int>)
        case sheet(Int)  // in `source.sheets`
        case name(String)
        case table(PartName)
        case pivotTables(PartName)  // of this cache
        case part(PartName)
        case workbook
    }

    private struct Cells {
        var area: CellArea
        var count: Int

        init(_ area: CellArea, count: Int? = nil) {
            self.area = area
            self.count =
                count ?? (area.lastRow - area.firstRow + 1) * (area.lastColumn - area.firstColumn + 1)
        }

        mutating func add(_ other: Cells) {
            count += other.count
            area = CellArea(
                firstRow: min(area.firstRow, other.area.firstRow),
                firstColumn: min(area.firstColumn, other.area.firstColumn),
                lastRow: max(area.lastRow, other.area.lastRow),
                lastColumn: max(area.lastColumn, other.area.lastColumn))
        }
    }

    /// What is known of the places of one fix.
    private struct Places {
        /// By the place of the sheet in `source.sheets`.
        var cells: [Int: Cells] = [:]
        /// Each has to be named, by one of its names.
        var others: [[Spot]] = []
        /// The number of a shared string: whatever cells show it.
        var string: Int?
        /// Cells on a sheet the workbook does not have.
        var isNowhere = false
    }

    private let fixes: [ContentFix]
    private let source: ContentBook
    private var places: [Int: Places] = [:]
    private var isFound: [Bool]
    private var isFalse: [Bool]
    /// The texts are true, the place is not.
    private var isElsewhere: [Bool]
    /// The first values that took the place of a formula of several cells.
    private var values: [Int: [(cell: CellAddress, value: ContentValue)]] = [:]
    /// Old texts of cells that are in the list of strings: the fix and the number.
    private var strings: [(fix: Int, string: Int)] = []
    /// For tests: the lines as they should be.
    private var truth: [ContentFix]?

    init(_ fixes: [ContentFix], _ source: ContentBook, isKept: Bool = false) {
        self.fixes = fixes
        self.source = source
        isFound = Array(repeating: false, count: fixes.count)
        isFalse = Array(repeating: false, count: fixes.count)
        isElsewhere = isFalse
        truth = isKept ? fixes : nil
    }

    // MARK: texts

    func note(_ number: Int, before: Text, after: Text) {
        let fix = fixes[number]
        if !before.isSaid(by: fix.before) || !after.isSaid(by: fix.after) { isFalse[number] = true }
        guard let known = truth?[number] else { return }
        func text(_ text: Text, _ old: SensitiveText?) -> SensitiveText? {
            text.isNeeded ? text.truths.first.map { SensitiveText(value: $0, sensitivity: .content) } : old
        }
        truth?[number] = ContentFix(
            id: known.id, place: known.place, alsoAt: known.alsoAt, before: text(before, known.before),
            after: text(after, known.after), loss: known.loss, input: known.input, recalculates: known.recalculates,
            mentions: known.mentions, consequences: known.consequences, values: known.values, edits: known.edits)
    }

    // MARK: cells

    /// `old` nil: the cell is new. `isTold`: this fix changes the cell as a whole and not only something inside of it.
    func cell(
        _ number: Int, _ address: CellAddress, of part: PartName, _ old: ObservedCell?, _ new: ObservedCell,
        isTold: Bool
    ) {
        let kind = fixes[number].kind
        // the line of a new name is about the sheet, wherever the name was written
        guard kind != .longSheetName else { return }
        if kind.mode == .adapt { return google(number, address, of: part, old, new) }
        add(
            CellArea(
                firstRow: address.row, firstColumn: address.column, lastRow: address.row, lastColumn: address.column),
            of: part, to: number)
        guard isTold else {
            // `whole` knows the text of a string that was cut by pieces
            if kind != .longText { note(number, before: .nothing, after: .nothing) }
            return
        }
        let inline = new.inline.map(ContentRules.text)
        switch kind {
        case .emptyHeading: note(number, before: .nothing, after: .name(inline ?? ""))
        case .otherHeading:
            if old?.type == "s", let string = old?.value.flatMap({ Int(WrittenText.trimmed($0)) }) {
                strings.append((number, string))
                note(
                    number, before: Text(truths: [], isNeeded: true, isTrue: { _ in true }), after: .name(inline ?? ""))
            } else {
                note(number, before: Self.shown(old), after: .name(inline ?? ""))
            }
        case .longText: note(number, before: .shown(old?.inline.map(ContentRules.text)), after: .shown(inline))
        case .notNumber: note(number, before: .shown(old?.value), after: .shown(new.value))
        case .notNumberFormula: note(number, before: .shown(old?.value), after: .nothing)
        case .badAddress: note(number, before: .shown(old?.formula?.text), after: .shown(new.value))
        case .argumentCount: note(number, before: .shown(old?.formula?.text), after: .shown(new.formula?.text))
        case .missingString, .missingStringFormula: note(number, before: .known(old?.value), after: .nothing)
        default: note(number, before: .nothing, after: .nothing)
        }
    }

    /// The line of a formula is about all of its cells, though one edit in the first of them may change it.
    private func google(
        _ number: Int, _ address: CellAddress, of part: PartName, _ old: ObservedCell?, _ new: ObservedCell
    ) {
        let formula = old?.formula
        let isShared = formula?.attributes["t"] == "shared"
        let group = isShared ? source.sharedFormula(at: address, of: part) : nil
        let array =
            formula?.attributes["t"] == "array" ? ContentBook.arrayArea(formula?.attributes["ref"], at: address) : nil
        var cells = Cells(
            CellArea(
                firstRow: address.row, firstColumn: address.column, lastRow: address.row, lastColumn: address.column))
        if let array {
            cells = Cells(array)
        } else if let group, new.formula != nil {
            cells = Cells(group.area, count: group.count)
        }
        add(cells, of: part, to: number)

        // hundreds of cells that never had a formula: the kind says it all
        guard fixes[number].kind != .frozenResult else { return note(number, before: .nothing, after: .nothing) }
        let text = group?.text ?? formula?.text
        var before = Text.shown(text)
        if let text, let stand = GoogleFormulaCheck.standIn(text), !stand.isRest {
            before = Text(truths: [stand.source, text], isNeeded: true)
        }
        var after = Text.shown(new.formula?.text)
        // every cell has a value of its own, and there is not one text for them
        if new.formula == nil, array == nil, (group?.count ?? 1) == 1 { after = Self.shown(new) }
        note(number, before: before, after: after)
        guard !fixes[number].values.isEmpty else { return }
        guard new.formula == nil else {
            isFalse[number] = true
            return
        }
        if array != nil {
            values[number] = source.array(at: address, of: part)?.first ?? []
        } else {
            add(address, new.inline == nil ? ArrayFormulas.value(new.value, type: new.type) : nil, to: number)
        }
    }

    /// Row by row, whatever the order of the file.
    private func add(_ cell: CellAddress, _ value: ContentValue?, to number: Int) {
        guard let value else {
            isFalse[number] = true
            return
        }
        ArrayFormulas.add(cell, value, to: &values[number, default: []])
    }

    /// Whether the values the line shows are those of its first cells.
    private func checkValues() {
        for (number, fix) in fixes.enumerated() where !fix.values.isEmpty {
            if !(values[number] ?? []).map(\.value).elementsEqual(fix.values, by: Self.isSame) {
                isFalse[number] = true
            }
        }
    }

    private static func isSame(_ a: ContentValue, _ b: ContentValue) -> Bool {
        switch (a, b) {
        case (.number(let a), .number(let b)), (.error(let a), .error(let b)): isSameText(a, b)
        case (.text(let a), .text(let b)): isSameText(a.value, b.value)
        case (.boolean(let a), .boolean(let b)): a == b
        default: false
        }
    }

    /// A cell that is no text of its own: the number, the word of an error, TRUE.
    private static func shown(_ cell: ObservedCell?) -> Text {
        if let inline = cell?.inline { return .shown(ContentRules.text(inline)) }
        var text = Text.shown(cell?.value)
        if cell?.type == "b", let value = cell?.value {
            let word = ContentBook.isTrue(WrittenText.trimmed(value)) ? "TRUE" : "FALSE"
            text.isTrue = { $0 == word }
        }
        return text
    }

    /// The cells of a row stand in another order.
    func row(_ number: Int, _ row: Int, of part: PartName) {
        add(
            CellArea(firstRow: row, firstColumn: 1, lastRow: row, lastColumn: XMLCellAddress.maxColumn), of: part,
            to: number)
        note(number, before: .nothing, after: .nothing)
    }

    private func add(_ area: CellArea, of part: PartName, to number: Int) { add(Cells(area), of: part, to: number) }

    private func add(_ cells: Cells, of part: PartName, to number: Int) {
        guard let sheet = sheet(of: part) else {
            places[number, default: Places()].isNowhere = true
            return
        }
        // half a million fixes of one cell each need no table
        if fixes[number].edits.count <= 4, places[number] == nil, truth == nil,
            case .cell(let first, _)? = fixes[number].edits.first?.site,
            fixes[number].edits.allSatisfy({ if case .cell(first, _) = $0.site { $0.part == part } else { false } })
        {
            isFound[number] = true
            isElsewhere[number] =
                !fixes[number].alsoAt.isEmpty
                || !isNamed(fixes[number].place, .cells(sheet: sheet, cells.area, cells.count...cells.count))
            return
        }
        if places[number, default: Places()].cells[sheet]?.add(cells) == nil {
            places[number, default: Places()].cells[sheet] = cells
        }
    }

    // MARK: elements

    /// `site`: not inside of a cell.
    func node(_ number: Int, _ site: ContentRules.Site) {
        let (kind, element, edit) = (fixes[number].kind, site.element, site.edit)
        let isString = kind == .longText && edit.part == source.related("sharedStrings")
        // the place of a text of the list is the cells that show it
        let spots = isString ? nil : spots(kind, site)
        if let spots, places[number]?.others.contains(where: { $0 == spots }) != true {
            places[number, default: Places()].others.append(spots)
        }
        var new: String?
        if case .setText(let text) = edit.operation { new = text }
        var value: (old: String?, new: String?)?
        if case .setAttribute(let name, let text) = edit.operation {
            value = (element.attributes.first { $0.name.isName(name) }?.value, text)
        }
        switch kind {
        // `whole` knows what is shown
        case .longText, .nameWithoutSheet, .totalsRow:
            if isString, case .node(let path) = edit.site, let step = path.first {
                // one line shows one text
                if let other = places[number]?.string, other != step.index { places[number]?.isNowhere = true }
                places[number, default: Places()].string = step.index
            }
        case .longSheetName:
            if spots != nil, let value { note(number, before: .name(value.old ?? ""), after: .name(value.new ?? "")) }
        case .emptyName, .nameLostSheet, .nameLostLink, .nameSeparator, .validationLostSheet, .validationTable,
            .longHeader:
            note(number, before: .shown(element.text), after: .shown(new))
        case .numberFormat, .longFontName, .fontSize, .pivotError:
            note(number, before: .shown(value?.old), after: .shown(value?.new))
        case .frozenPane, .cellFont, .missingRuleFormat:
            note(number, before: .known(value?.old), after: .known(value?.new))
        case .themeLost, .customPartLost, .propertiesLost:
            if element.name == "Relationship" {
                note(number, before: .known(element.attribute("Target")), after: .nothing)
            }
        default: note(number, before: .nothing, after: .nothing)
        }
    }

    /// nil: the line has another edit to speak of.
    private func spots(_ kind: FixKind, _ site: ContentRules.Site) -> [Spot]? {
        let (part, element) = (site.edit.part, site.element)
        let isOfWorkbook = part.asciiLowercased == source.workbook?.asciiLowercased
        switch kind {
        case .longSheetName:
            guard isOfWorkbook, element.name == "sheet" else { return nil }
            return sheets { $0.index == Self.index(site) }
        case .lostSheetLink:
            // `ContentRules` lets one sheet back at a time
            return sheets { $0.part == nil }
        case .mergeOverlap where element.name == "mergeCells": return nil
        default: break
        }
        if part.asciiLowercased == PartName.contentTypes.asciiLowercased { return nil }
        if isOfWorkbook {
            var name = element.name == "definedName" ? element.attribute("name") : nil
            if case .insert(let new, _) = site.edit.operation, element.name == "definedNames" {
                name = new.attributes.first { $0.name == XMLName(nil, "name") }?.value
            }
            return name.map { [.name($0)] } ?? [.workbook, .part(part)]
        }
        if let sheet = sheet(of: part) { return spots(in: sheet, site) }
        if let table = source.tables.first(where: { $0.part == part }) { return spots(in: table, kind, site) }
        if source.contentType(of: part)?.lowercased().hasSuffix("pivotcachedefinition+xml") == true {
            return [pivotTables(of: part).isEmpty ? .part(part) : .pivotTables(part)]
        }
        let drawn = drawings(part)
        return drawn.isEmpty ? [.part(part)] : drawn.map(Spot.sheet)
    }

    private static func index(_ site: ContentRules.Site) -> Int? {
        guard case .node(let path) = site.edit.site else { return nil }
        return path.last?.index
    }

    /// The nearest list of cells around the element is its place; without one it is the sheet.
    private func spots(in sheet: Int, _ site: ContentRules.Site) -> [Spot] {
        for element in site.chain.dropFirst().reversed() {
            if let areas = Self.areas(element) { return [cells(areas, sheet)] }
        }
        // a wrapper without any place of its own around some that have one
        let inside = Self.inside(site.element)
        if site.chain.count > 1, !inside.isEmpty { return [cells(inside, sheet), .sheet(sheet)] }
        return [.sheet(sheet)]
    }

    private func spots(in table: ContentBook.Table, _ kind: FixKind, _ site: ContentRules.Site) -> [Spot] {
        guard let sheet = sheet(of: table.sheet) else { return [.table(table.part)] }
        if kind == .totalsRow, case .node(let path) = site.edit.site, path.count >= 2 {
            let column = table.area.first.column + path[1].index
            let row = table.area.last.row
            return [
                .cells(
                    sheet: sheet, CellArea(firstRow: row, firstColumn: column, lastRow: row, lastColumn: column), 1...1)
            ]
        }
        for element in site.chain.dropFirst().reversed() {
            if let areas = Self.areas(element) { return [cells(areas, sheet)] }
        }
        return [.table(table.part)]
    }

    private func cells(_ areas: [CellArea], _ sheet: Int) -> Spot {
        var all = Cells(areas[0])
        for area in areas.dropFirst() { all.add(Cells(area)) }
        func isOverlap(_ a: CellArea, _ b: CellArea) -> Bool {
            a.firstRow <= b.lastRow && b.firstRow <= a.lastRow && a.firstColumn <= b.lastColumn
                && b.firstColumn <= a.lastColumn
        }
        let isSure =
            areas.count < 100
            && areas.indices.allSatisfy { i in areas[..<i].allSatisfy { !isOverlap($0, areas[i]) } }
        let least = isSure ? all.count : areas.map { Cells($0).count }.max() ?? 1
        return .cells(sheet: sheet, all.area, least...all.count)
    }

    /// The cells an element of a sheet is about.
    private static func areas(_ element: ObservedElement) -> [CellArea]? {
        var list = element.attribute("sqref") ?? element.children.first { $0.name == "sqref" }?.text
        if ["mergeCell", "autoFilter"].contains(element.name) { list = element.attribute("ref") }
        guard let list else { return nil }
        let areas = list.split(whereSeparator: \.isWhitespace).map { ContentBook.area(String($0)) }
        let known = areas.compactMap { area in
            area.map {
                CellArea(
                    firstRow: min($0.first.row, $0.last.row), firstColumn: min($0.first.column, $0.last.column),
                    lastRow: max($0.first.row, $0.last.row), lastColumn: max($0.first.column, $0.last.column))
            }
        }
        return known.isEmpty || known.count != areas.count ? nil : known
    }

    private static func inside(_ element: ObservedElement) -> [CellArea] {
        element.children.flatMap { areas($0) ?? inside($0) }
    }

    // MARK: the workbook

    private func sheets(_ isMeant: (ContentBook.Sheet) -> Bool) -> [Spot] {
        source.sheets.indices.filter { isMeant(source.sheets[$0]) }.map(Spot.sheet)
    }

    private lazy var sheetOfPart: [String: Int] = {
        var sheets: [String: Int] = [:]
        for (index, sheet) in source.sheets.enumerated() {
            guard let part = sheet.part, sheets[part.asciiLowercased] == nil else { continue }
            sheets[part.asciiLowercased] = index
        }
        // the only sheet without a part and the only part without a sheet: a fix brings them together
        let lost = source.sheets.indices.filter { source.sheets[$0].part == nil }
        let orphans = source.worksheets.filter { sheets[$0.asciiLowercased] == nil }
        if lost.count == 1, orphans.count == 1, fixes.contains(where: { $0.kind == .lostSheetLink }) {
            sheets[orphans[0].asciiLowercased] = lost[0]
        }
        return sheets
    }()

    private func sheet(of part: PartName) -> Int? { sheetOfPart[part.asciiLowercased] }

    /// The sheets that show this drawing.
    private func drawings(_ part: PartName) -> [Int] {
        if let known = sheetsOfDrawing[part] { return known }
        let sheets = source.sheets.indices.filter { index in
            source.relationships(of: source.sheets[index].part).contains {
                ["drawing", "vmlDrawing"].contains($0.kind) && $0.part == part
            }
        }
        sheetsOfDrawing[part] = sheets
        return sheets
    }
    private var sheetsOfDrawing: [PartName: [Int]] = [:]

    /// The names of the pivot tables with this cache.
    private func pivotTables(of cache: PartName) -> [String] {
        if let known = tablesOfCache[cache] { return known }
        // a table no sheet has is nowhere to be seen
        let linked = source.sheets.compactMap(\.part).flatMap { source.relationships(of: $0) }
        let tables = linked.filter { $0.kind == "pivotTable" }.compactMap(\.part).filter { table in
            source.relationships(of: table).contains { $0.kind == "pivotCacheDefinition" && $0.part == cache }
        }
        let names = tables.compactMap { source.root($0)?.attribute("name") }
        tablesOfCache[cache] = names
        return names
    }
    private var tablesOfCache: [PartName: [String]] = [:]

    // MARK: the answer

    /// By the number of the fix: the lines whose text is wrong, those whose place alone is, and those nothing was noted
    /// of. Call it when every edit was noted.
    func finish() throws(SheetFormError) -> (wrong: [Int], elsewhere: [Int], unknown: [Int]) {
        let wanted = Set(places.values.compactMap(\.string))
        let users = wanted.isEmpty ? [:] : try self.users(of: wanted)
        for (number, own) in places {
            var own = own
            if let string = own.string {
                // the text of another cell needs a line of its own
                if !own.cells.isEmpty || !own.others.isEmpty { own.isNowhere = true }
                own.cells = users[string] ?? [:]
                // no cell shows it
                if own.cells.isEmpty, let part = source.related("sharedStrings") { own.others = [[.part(part)]] }
            }
            check(number, own)
        }
        let texts = source.strings(Set(strings.map(\.string)))
        checkValues()
        for (number, string) in strings {
            note(number, before: .shown(texts[string]), after: Text(truths: [], isNeeded: false, isTrue: { _ in true }))
        }
        return (
            fixes.indices.filter { isFalse[$0] }, fixes.indices.filter { isElsewhere[$0] && !isFalse[$0] },
            fixes.indices.filter { !isFound[$0] }
        )
    }

    private func check(_ number: Int, _ own: Places) {
        let fix = fixes[number]
        let spots =
            own.others
            + own.cells.sorted { $0.key < $1.key }.map { sheet, cells in
                [.cells(sheet: sheet, cells.area, cells.count...cells.count)]
            }
        if truth != nil {
            let said = spots.compactMap { $0.first.flatMap(place) }
            guard let known = truth?[number], let place = said.first else { return }
            truth?[number] = ContentFix(
                id: known.id, place: place, alsoAt: Array(said.dropFirst()), before: known.before, after: known.after,
                loss: known.loss, input: known.input, recalculates: known.recalculates, mentions: known.mentions,
                consequences: known.consequences, values: known.values, edits: known.edits)
        }
        guard !spots.isEmpty || own.isNowhere else { return }
        isFound[number] = true
        // each spot is named, and nothing else is
        var rest = spots
        for place in [fix.place] + fix.alsoAt {
            if let index = rest.firstIndex(where: { $0.contains { isNamed(place, $0) } }) {
                rest.remove(at: index)
            } else if !spots.contains(where: { $0.contains { isOther(place, $0) } }) {
                isElsewhere[number] = true
            }
        }
        if !rest.isEmpty || own.isNowhere { isElsewhere[number] = true }
    }

    /// More than one pivot table of a cache may be named.
    private func isOther(_ place: ContentPlace, _ spot: Spot) -> Bool {
        if case .pivotTables = spot { isNamed(place, spot) } else { false }
    }

    private func isNamed(_ place: ContentPlace, _ spot: Spot) -> Bool {
        switch (place, spot) {
        case (.cells(let key, let name, let range, let count), .cells(let sheet, let area, let counts)):
            range == area && counts ~= count && isSheet(key, name, sheet)
        case (.sheet(let key, let name), .sheet(let sheet)): isSheet(key, name, sheet)
        case (.name(let name), .name(let own)):
            Self.isSame(name, own) || own.hasPrefix("_xlnm.") && Self.isSame(name, String(own.dropFirst(6)))
        case (.table(let name), .table(let part)):
            ["displayName", "name"].contains { attribute in
                source.root(part)?.attribute(attribute).map { Self.isSame(name, $0) } == true
            }
        case (.pivotTable(let name), .pivotTables(let cache)): pivotTables(of: cache).contains { Self.isSame(name, $0) }
        case (.part(let part), .part(let own)): part.asciiLowercased == own.asciiLowercased
        case (.workbook, .workbook): true
        default: false
        }
    }

    private static func isSame(_ shown: SensitiveText, _ name: String) -> Bool {
        isSameText(shown.value, name) || isSameText(shown.value, WrittenText.decoded(name))
    }

    private func isSheet(_ key: SheetKey, _ name: SensitiveText, _ index: Int) -> Bool {
        guard Self.isSame(name, source.sheets[index].name) else { return false }
        return switch key {
        case .part(let part): sheet(of: part) == index
        case .tabIndex(let tab): tab == index
        }
    }

    // MARK: strings

    /// The cells of every sheet that show one of these strings.
    private func users(of strings: Set<Int>) throws(SheetFormError) -> [Int: [Int: Cells]] {
        var users: [Int: [Int: Cells]] = [:]
        for (part, sheet) in sheetOfPart.sorted(by: { $0.value < $1.value }) {
            guard let part = source.part(part), source.worksheets.contains(part) else { continue }
            for (string, cells) in try StringUsers.read(part, strings, source) {
                users[string, default: [:]][sheet] = cells
            }
        }
        return users
    }

    /// Finds the cells of one sheet that show a string of the list.
    private final class StringUsers: XMLEventHandler {
        private static let vocabulary = XMLVocabulary(
            ["row", "c", "v"].map { XMLName(.spreadsheetML, $0) } + ["r", "t"].map { XMLName(nil, $0) })
        private static let row = vocabulary.id(of: XMLName(.spreadsheetML, "row"))
        private static let cell = vocabulary.id(of: XMLName(.spreadsheetML, "c"))
        private static let value = vocabulary.id(of: XMLName(.spreadsheetML, "v"))
        private static let address = vocabulary.id(of: XMLName(nil, "r"))
        private static let type = vocabulary.id(of: XMLName(nil, "t"))

        private let strings: Set<Int>
        private var (rowNumber, column) = (0, 0)
        private var isString = false
        private var found: [Int: Cells] = [:]

        private init(_ strings: Set<Int>) { self.strings = strings }

        static func read(
            _ part: PartName, _ strings: Set<Int>, _ book: ContentBook
        ) throws(SheetFormError) -> [Int: Cells] {
            let users = StringUsers(strings)
            do throws(PartReadError) {
                let summary = try XMLReader(vocabulary: vocabulary, limits: book.limits)
                    .parse(try book.stream(part), handler: users)
                if summary.cancelled { throw .missing }
            } catch {
                if Task.isCancelled { throw .cancelled }
                throw .unreadable(row: nil)
            }
            return users.found
        }

        func start(_ element: borrowing XMLStartElement) -> XMLDirective {
            guard let name = element.name else { return .proceed }
            if name == Self.row {
                // a row or a cell without an address follows the one before it
                rowNumber = Self.address.flatMap { element.attribute($0) }.flatMap { Int($0) } ?? rowNumber + 1
                column = 0
            } else if name == Self.cell {
                isString = Self.type.flatMap { element.attribute($0) } == "s"
                let address = Self.address.flatMap { element.attribute($0) }.flatMap { ContentBook.address($0[...]) }
                column = address?.column ?? column + 1
                if let address { rowNumber = address.row }
            } else if name == Self.value, isString {
                return .collectText
            }
            return .proceed
        }

        func text(_ value: String, of name: XMLNameID?, depth: Int) -> XMLDirective {
            // whatever a reader may take for this number: a cell more is a refusal, a cell less a silent change
            guard let number = Double(WrittenText.trimmed(value)).flatMap({ Int(exactly: $0) }),
                strings.contains(number)
            else {
                return .proceed
            }
            let cell = Cells(
                CellArea(firstRow: rowNumber, firstColumn: column, lastRow: rowNumber, lastColumn: column))
            if found[number]?.add(cell) == nil { found[number] = cell }
            return .proceed
        }
    }
}

// MARK: - the lines as they should be, for tests

extension ContentLines {
    /// The same fixes with the places and texts that are true; empty if the lines were not kept.
    var expected: [ContentFix] { truth ?? [] }

    private func place(_ spot: Spot) -> ContentPlace? {
        func name(_ text: String) -> SensitiveText { SensitiveText(value: text, sensitivity: .userName) }
        func key(_ sheet: Int) -> (SheetKey, SensitiveText) {
            let own = source.sheets[sheet]
            return (own.part.map(SheetKey.part) ?? .tabIndex(sheet), name(own.name))
        }
        switch spot {
        case .cells(let sheet, let area, let count):
            return .cells(sheet: key(sheet).0, name: key(sheet).1, range: area, count: count.upperBound)
        case .sheet(let sheet): return .sheet(key(sheet).0, name: key(sheet).1)
        case .name(let text): return .name(name(text))
        case .table(let part): return source.root(part)?.attribute("displayName").map { .table(name($0)) }
        case .pivotTables(let cache): return pivotTables(of: cache).first.map { .pivotTable(name($0)) }
        case .part(let part): return .part(part)
        case .workbook: return .workbook
        }
    }
}
