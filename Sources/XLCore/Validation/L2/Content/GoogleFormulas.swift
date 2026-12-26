import XLPackage

/// The shared formulas of one sheet: a text in the first cell, and all cells that point to it.
struct SharedFormulas {
    struct Group {
        let text: String
        var area: CellArea
        var count: Int
    }

    private let groups: [Group]
    private let cells: [CellAddress: Int]

    func group(of address: CellAddress) -> Group? { cells[address].map { groups[$0] } }

    /// nil: the sheet cannot be read.
    static func read(_ part: PartName, _ book: ContentBook) -> SharedFormulas? {
        let reader = Reader()
        guard let stream = try? book.stream(part),
            let summary = try? XMLReader(vocabulary: FormulaCells.vocabulary, limits: book.limits)
                .parse(stream, handler: reader), !summary.cancelled
        else { return nil }
        return SharedFormulas(groups: reader.groups, cells: reader.cells)
    }

    private final class Reader: XMLEventHandler {
        private var place = FormulaCells()
        private(set) var groups: [Group] = []
        private(set) var cells: [CellAddress: Int] = [:]
        /// By `si`: the number of a group that is complete may be used again.
        private var open: [String: Int] = [:]
        private var isHead = false
        private var number: String?

        func start(_ element: borrowing XMLStartElement) -> XMLDirective {
            guard place.start(element) else { return .proceed }
            number =
                FormulaCells.attribute(FormulaCells.type, element) == "shared"
                ? FormulaCells.attribute(FormulaCells.index, element) ?? "" : nil
            isHead = FormulaCells.attribute(FormulaCells.area, element) != nil
            return number == nil ? .proceed : .collectText
        }

        func text(_ value: String, of name: XMLNameID?, depth: Int) -> XMLDirective {
            guard let number, let address = place.address else { return .proceed }
            let cell = CellArea(
                firstRow: address.row, firstColumn: address.column, lastRow: address.row, lastColumn: address.column)
            if value.isEmpty {
                guard let index = open[number] else { return .proceed }
                let area = groups[index].area
                groups[index].area = CellArea(
                    firstRow: min(area.firstRow, cell.firstRow), firstColumn: min(area.firstColumn, cell.firstColumn),
                    lastRow: max(area.lastRow, cell.lastRow), lastColumn: max(area.lastColumn, cell.lastColumn))
                groups[index].count += 1
                cells[address] = index
            } else {
                // a text without an area in a group that has one is a formula of this cell alone
                if isHead || open[number] == nil { open[number] = groups.count }
                cells[address] = groups.count
                groups.append(Group(text: value, area: cell, count: 1))
            }
            return .proceed
        }
    }
}

/// What the array formulas of a sheet have calculated, as it is written in the cells of their areas.
struct ArrayFormulas {
    struct Result {
        fileprivate let area: CellArea
        fileprivate var count = 0
        fileprivate var isBroken = false
        /// Every cell has a value, and none of them is an error.
        var isWhole: Bool {
            let (height, width) = (area.lastRow - area.firstRow + 1, area.lastColumn - area.firstColumn + 1)
            return !isBroken && count == height * width
        }
        /// Of the first cells, row by row; nil: one of them is not in the cell itself.
        fileprivate(set) var first: [(cell: CellAddress, value: ContentValue)]? = []
    }

    /// By the cell with the formula.
    private(set) var results: [CellAddress: Result] = [:]

    static func value(_ text: String?, type: String?) -> ContentValue? {
        guard let text else { return nil }
        return switch type {
        case nil, "n": .number(text)
        case "str": .text(SensitiveText(value: text, sensitivity: .content))
        case "b": .boolean(ContentBook.isTrue(WrittenText.trimmed(text)))
        case "e": .error(text)
        default: nil
        }
    }

    /// Keeps the first ones, whatever the order they come in.
    static func add(
        _ cell: CellAddress, _ value: ContentValue, to list: inout [(cell: CellAddress, value: ContentValue)]
    ) {
        if list.count == ContentFix.shownValues, let last = list.last, last.cell < cell { return }
        list.append((cell, value))
        list.sort { $0.cell < $1.cell }
        if list.count > ContentFix.shownValues { list.removeLast() }
    }

    /// nil: the sheet cannot be read.
    static func read(_ part: PartName, _ book: ContentBook) -> ArrayFormulas? {
        let reader = Reader()
        guard let stream = try? book.stream(part),
            let summary = try? XMLReader(vocabulary: FormulaCells.vocabulary, limits: book.limits)
                .parse(stream, handler: reader), !summary.cancelled
        else { return nil }
        return ArrayFormulas(results: reader.results)
    }

    private final class Reader: XMLEventHandler {
        private var place = FormulaCells()
        private(set) var results: [CellAddress: Result] = [:]
        /// The arrays that reach the row being read, by column.
        private var open: [Int: CellAddress] = [:]
        private var last: CellAddress?
        private var type: String?
        private var value: String?

        func start(_ element: borrowing XMLStartElement) -> XMLDirective {
            if place.start(element) {
                guard FormulaCells.attribute(FormulaCells.type, element) == "array", let address = place.address,
                    let area = FormulaCells.attribute(FormulaCells.area, element).flatMap(ContentBook.area)
                else { return .proceed }
                results[address] = Result(
                    area: CellArea(
                        firstRow: area.first.row, firstColumn: area.first.column, lastRow: area.last.row,
                        lastColumn: area.last.column))
                guard area.first.column <= area.last.column else { return .proceed }
                for column in area.first.column...area.last.column { open[column] = address }
            } else if FormulaCells.isCell(element.name) {
                (type, value) = (FormulaCells.attribute(FormulaCells.type, element), nil)
            } else if FormulaCells.isValue(element.name), !open.isEmpty {
                return .collectText
            }
            return .proceed
        }

        func text(_ text: String, of name: XMLNameID?, depth: Int) -> XMLDirective {
            value = text
            return .proceed
        }

        func end(_ name: XMLNameID?, depth: Int) -> XMLDirective {
            guard FormulaCells.isCell(name), let address = place.address, let head = open[address.column],
                var result = results[head]
            else { return .proceed }
            guard address.row <= result.area.lastRow else {
                open[address.column] = nil
                return .proceed
            }
            result.count += 1
            // the same cell twice would count for another one that is not there
            if value == nil || type == "e" || last.map({ $0 >= address }) == true { result.isBroken = true }
            last = address
            if let own = ArrayFormulas.value(value, type: type), var first = result.first {
                ArrayFormulas.add(address, own, to: &first)
                result.first = first
            } else if result.first.map({ $0.count < ContentFix.shownValues }) == true {
                result.first = nil
            }
            results[head] = result
            return .proceed
        }
    }
}

/// Where in a sheet the reader stands: the cell of a formula. One without an address follows the one before it.
private struct FormulaCells {
    static let formula = XMLName(.spreadsheetML, "f")
    static let (type, index, area) = (XMLName(nil, "t"), XMLName(nil, "si"), XMLName(nil, "ref"))
    private static let (row, cell, reference) = (
        XMLName(.spreadsheetML, "row"), XMLName(.spreadsheetML, "c"), XMLName(nil, "r")
    )
    private static let value = XMLName(.spreadsheetML, "v")
    static let name = XMLName(.spreadsheetML, "definedName")
    static let vocabulary = XMLVocabulary(
        [formula, type, index, area, row, cell, reference, value, name] + L2Places.texts + L2Places.attributes)
    private static let (formulaID, rowID, cellID, valueID) = (
        vocabulary.id(of: formula), vocabulary.id(of: row), vocabulary.id(of: cell), vocabulary.id(of: value)
    )

    static func isCell(_ name: XMLNameID?) -> Bool { name != nil && name == cellID }
    static func isValue(_ name: XMLNameID?) -> Bool { name != nil && name == valueID }

    private var (number, column) = (0, 0)
    var address: CellAddress? { CellAddress(row: number, column: column) }

    static func attribute(_ name: XMLName, _ element: borrowing XMLStartElement) -> String? {
        vocabulary.id(of: name).flatMap { element.attribute($0) }
    }

    /// Whether a formula of a cell begins.
    mutating func start(_ element: borrowing XMLStartElement) -> Bool {
        guard let name = element.name else { return false }
        if name == Self.rowID {
            number = Self.attribute(Self.reference, element).flatMap { Int($0) } ?? number + 1
            column = 0
        } else if name == Self.cellID {
            let address = Self.attribute(Self.reference, element).flatMap { ContentBook.address($0[...]) }
            column = address?.column ?? column + 1
            if let address { number = address.row }
        }
        return name == Self.formulaID
    }
}

/// `IFERROR(__xludf.DUMMYFUNCTION(…),constant)` is the constant as long as nothing in the workbook answers to that name,
/// and it may be one as long as no formula asks whether the cell holds a formula. Both are searched for in the whole
/// archive; a place that is not certain counts as found.
struct FrozenFormulas {
    private let source: ContentBook

    init(_ source: ContentBook) { self.source = source }

    func failures(of fixes: [ContentFix]) throws(SheetFormError) -> [ContentL2Failure] {
        let frozen = fixes.filter { [.frozenResult, .frozenFormula, .frozenError].contains($0.kind) }
        guard let first = frozen.first else { return [] }
        func failure(_ fix: ContentFix) -> ContentL2Failure {
            ContentL2Failure(reason: .heavierLoss, part: fix.edits.first?.part, culprit: fix.id)
        }
        let names = source.workbook.flatMap(source.root)?.children.first { $0.name == "definedNames" }?.children ?? []
        let isAnswered = names.contains { name in
            WrittenText.decoded(name.attribute("name") ?? "").lowercased().hasSuffix("dummyfunction")
        }
        if isAnswered || source.mayHold(.macros) { return [failure(first)] }

        guard let parts = source.markup else { throw .unreadable(row: nil) }
        var asked = AskedCells(source)
        for part in parts where part.relationshipsSource == nil {
            if Task.isCancelled { throw .cancelled }
            try asked.read(part, source)
        }
        return frozen.filter { fix in
            fix.edits.contains { edit in
                if case .cell(let address, _) = edit.site { asked.contains(address, of: edit.part) } else { true }
            }
        }.map(failure)
    }
}

/// The cells `ISFORMULA` and `FORMULATEXT` are asked about, or the old `GET.CELL` in a name.
private struct AskedCells {
    /// By the title of the sheet, without regard to case.
    private let sheets: [String: PartName]
    private var isAnywhere = false
    /// By the part in lower case.
    private var cells: [String: Set<CellAddress>] = [:]
    private var areas: [String: Set<CellArea>] = [:]

    init(_ source: ContentBook) {
        sheets = Dictionary(
            source.sheets.compactMap { sheet in sheet.part.map { (sheet.name.lowercased(), $0) } },
            uniquingKeysWith: { first, _ in first })
    }

    func contains(_ address: CellAddress, of part: PartName) -> Bool {
        isAnywhere || cells[part.asciiLowercased]?.contains(address) == true
            || areas[part.asciiLowercased]?.contains {
                $0.firstRow...$0.lastRow ~= address.row && $0.firstColumn...$0.lastColumn ~= address.column
            } == true
    }

    mutating func read(_ part: PartName, _ book: ContentBook) throws(SheetFormError) {
        let reader = Reader()
        do throws(PartReadError) {
            let summary = try XMLReader(vocabulary: FormulaCells.vocabulary, limits: book.limits)
                .parse(try book.stream(part), handler: reader)
            if summary.cancelled { throw .missing }
        } catch {
            if Task.isCancelled { throw .cancelled }
            throw .unreadable(row: nil)
        }
        for (formula, isFixed) in reader.found { add(formula, isFixed: isFixed, part) }
        // `GET.CELL(6,…)`, `GET.FORMULA(…)`: of whatever cell the name is asked about
        for name in reader.names where !isAnywhere {
            let pieces = WrittenFormula(name).pieces
            isAnywhere = pieces.contains { $0.kind == .word && $0.string.uppercased().hasPrefix("GET.") }
        }
    }

    /// `isFixed`: the formula stands in one cell, so its addresses mean what they say.
    private mutating func add(_ formula: String, isFixed: Bool, _ part: PartName) {
        let pieces = WrittenFormula(formula).pieces.filter {
            !($0.bytes.count == 1 && WrittenText.isBlank($0.bytes.first))
        }
        func function(_ piece: WrittenFormula.Piece) -> String {
            guard piece.kind == .word else { return "" }
            let name = piece.string.uppercased()
            return name.hasPrefix("_XLFN.") ? String(name.dropFirst(6)) : name
        }
        let questions = pieces.indices.filter { ["ISFORMULA", "FORMULATEXT"].contains(function(pieces[$0])) }
        guard !questions.isEmpty else { return }
        // `x1` may be a parameter, and then it is not the cell X1
        guard isFixed, !pieces.contains(where: { ["LAMBDA", "LET"].contains(function($0)) }) else {
            isAnywhere = true
            return
        }
        for index in questions { ask(pieces[(index + 1)...], part) }
    }

    /// `(A1)`, `(A1:B2)`, `(A:A)`, with a sheet of this workbook in front or without.
    private mutating func ask(_ rest: ArraySlice<WrittenFormula.Piece>, _ part: PartName) {
        var rest = rest
        guard rest.popFirst()?.isByte("(") == true, let end = rest.firstIndex(where: { $0.isByte(")") }) else {
            isAnywhere = true
            return
        }
        rest = rest[..<end]
        var part: PartName? = part
        if let sheet = rest.first.flatMap(WrittenFormula.sheet) {
            guard sheet.book == nil, sheet.names.count == 1 else {
                isAnywhere = true
                return
            }
            part = sheets[sheet.names[0].lowercased()]
            rest = rest.dropFirst()
        }
        guard let first = rest.first, let last = rest.last, first.kind == .word, last.kind == .word,
            rest.count == 1 || rest.count == 3 && rest[rest.startIndex + 1].isByte(":"),
            let area = Self.area(first.bytes, last.bytes)
        else {
            isAnywhere = true
            return
        }
        // of a sheet that is not there nothing is asked
        guard let part else { return }
        if rest.count == 1, let address = CellAddress(row: area.firstRow, column: area.firstColumn),
            area.firstRow == area.lastRow, area.firstColumn == area.lastColumn
        {
            cells[part.asciiLowercased, default: []].insert(address)
        } else {
            areas[part.asciiLowercased, default: []].insert(area)
        }
    }

    private static func area(_ first: ArraySlice<UInt8>, _ last: ArraySlice<UInt8>) -> CellArea? {
        guard let kind = WrittenFormula.reference(first), kind == WrittenFormula.reference(last) else { return nil }
        func ends(_ word: ArraySlice<UInt8>) -> (row: Int, column: Int) {
            let letters = word.filter { 0x41...0x5A ~= $0 & 0xDF }
            let digits = word.filter { 0x30...0x39 ~= $0 }
            return (digits.reduce(0) { $0 * 10 + Int($1) - 48 }, letters.reduce(0) { $0 * 26 + Int($1 & 0xDF) - 64 })
        }
        let (a, b) = (ends(first), ends(last))
        let rows = kind == .column ? 1...Int(XMLCellAddress.maxRow) : min(a.row, b.row)...max(a.row, b.row)
        let columns =
            kind == .row ? 1...Int(XMLCellAddress.maxColumn) : min(a.column, b.column)...max(a.column, b.column)
        return CellArea(
            firstRow: rows.lowerBound, firstColumn: columns.lowerBound, lastRow: rows.upperBound,
            lastColumn: columns.upperBound)
    }

    /// The formulas of one part with a word that may ask.
    private final class Reader: XMLEventHandler {
        private static let places = L2Places.Lookup(FormulaCells.vocabulary)
        private(set) var found: [(formula: String, isFixed: Bool)] = []
        /// What stands behind the names of the workbook.
        private(set) var names: [String] = []
        private var isFixed = false

        func start(_ element: borrowing XMLStartElement) -> XMLDirective {
            if Self.places.hasFormula(element) {
                for name in L2Places.attributes {
                    if let value = FormulaCells.attribute(name, element) { add(value, isFixed: false) }
                }
            }
            guard Self.places.isText(element.name) else { return .proceed }
            let isOfCell = element.name == FormulaCells.vocabulary.id(of: FormulaCells.formula)
            isFixed = isOfCell && FormulaCells.attribute(FormulaCells.type, element) != "shared"
            return .collectText
        }

        func text(_ value: String, of name: XMLNameID?, depth: Int) -> XMLDirective {
            add(value, isFixed: isFixed)
            if name == FormulaCells.vocabulary.id(of: FormulaCells.name) { names.append(value) }
            return .proceed
        }

        private func add(_ text: String, isFixed: Bool) {
            if Self.mayAsk(text) { found.append((text, isFixed)) }
        }

        /// `FORMULA` in any case; the text is taken apart only then.
        private static func mayAsk(_ text: String) -> Bool {
            let word = Array("formula".utf8)
            var matched = 0
            for byte in text.utf8 {
                let letter = byte | 0x20
                matched = letter == word[matched] ? matched + 1 : letter == word[0] ? 1 : 0
                if matched == word.count { return true }
            }
            return false
        }
    }
}
