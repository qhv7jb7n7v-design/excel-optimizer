import XLPackage

/// The closed list of places where the number `[N]` of an external link stands (card LINK-001, 2.2; ADR-0013, item 5).
/// The search and the edit read this one table; L2 has its own. A number anywhere else is in an unknown place: it
/// holds its link and must not move. A new place needs a check in Excel and a change of the card.
package enum FormulaPlaces {
    package enum Access: Sendable, Hashable {
        /// The number is changed.
        case edited
        /// A formula, but its number is not changed: `oleObject/@link` until Excel is seen to follow it.
        case closed
    }

    /// Elements whose text is a formula.
    package static let texts: [XMLName] =
        ["f", "definedName", "formula", "formula1", "formula2", "calculatedColumnFormula", "totalsRowFormula"]
        .map { XMLName(.spreadsheetML, $0) }
        + [XMLName(.chart, "f"), XMLName(.chart2012, "f"), XMLName(.chartEx, "f"), XMLName(.excel2006, "f")]
        + ["FmlaMacro", "FmlaLink", "FmlaRange", "FmlaGroup", "FmlaPict", "FmlaTxbx"].map { XMLName(.vmlExcel, $0) }

    package struct Attribute: Sendable, Hashable {
        package let element: XMLName
        /// Always without a namespace.
        package let name: XMLName
        package let access: Access
    }

    /// Attributes whose value is a formula.
    package static let attributes: [Attribute] = {
        func list(_ namespace: XMLNamespace, _ elements: [String], _ names: [String], _ access: Access = .edited)
            -> [Attribute]
        {
            elements.flatMap { element in
                names.map {
                    Attribute(element: XMLName(namespace, element), name: XMLName(nil, $0), access: access)
                }
            }
        }
        // the shapes of a sheet and those drawn on a chart
        return [XMLNamespace.spreadsheetDrawing, .chartDrawing].flatMap {
            list($0, ["sp", "pic", "cxnSp", "graphicFrame"], ["macro"]) + list($0, ["sp"], ["textlink"])
        }
            + list(.spreadsheetML, ["controlPr"], ["macro", "linkedCell", "listFillRange"])
            + list(
                .spreadsheetML2009, ["formControlPr"], ["fmlaLink", "fmlaRange", "fmlaGroup", "fmlaTxbx", "fmlaMacro"])
            + list(.spreadsheetML, ["cacheField", "calculatedItem"], ["formula"])
            + list(.spreadsheetML, ["oleObject"], ["link"], .closed)
    }()

    /// Every name of the table, for a vocabulary.
    package static let names: [XMLName] = {
        var seen: Set<XMLName> = []
        return (texts + attributes.flatMap { [$0.element, $0.name] }).filter { seen.insert($0).inserted }
    }()

    /// The elements whose attributes a walk has to look up.
    package static let elementsWithAttributes: [XMLName] = {
        var seen: Set<XMLName> = []
        return attributes.map(\.element).filter { seen.insert($0).inserted }
    }()

    /// The table in the ids of one vocabulary, which must hold `names`.
    package struct Lookup: Sendable {
        private let textIDs: Set<XMLNameID>
        private let attributeIDs: [XMLNameID: [(name: XMLNameID, access: Access)]]

        package init(_ vocabulary: XMLVocabulary) {
            textIDs = Set(FormulaPlaces.texts.compactMap(vocabulary.id(of:)))
            var found: [XMLNameID: [(name: XMLNameID, access: Access)]] = [:]
            for place in FormulaPlaces.attributes {
                guard let element = vocabulary.id(of: place.element), let name = vocabulary.id(of: place.name) else {
                    continue
                }
                found[element, default: []].append((name, place.access))
            }
            attributeIDs = found
        }

        package func isText(_ element: XMLNameID) -> Bool { textIDs.contains(element) }

        package func attributes(of element: XMLNameID) -> [(name: XMLNameID, access: Access)] {
            attributeIDs[element] ?? []
        }
    }
}

/// `[digits]` in the text of a formula.
package struct BracketNumber: Sendable, Hashable {
    package enum Meaning: Sendable, Hashable {
        /// The number of an external link; 0 is this book.
        case link
        /// Inside a text constant, or the name of a column of a named table: it holds the link of that number and
        /// stays.
        case text
        /// Neither for certain: it holds the link, and the link must not move. So is a `[N]` with no table before it,
        /// which a file does not hold, and one with a sheet after it that the lexer takes for a column.
        case unknown
    }

    package let number: UInt32
    /// The digits, as UTF-8 offsets of the text: what `RawFormula.digits` takes.
    package let range: Range<Int>
    package let meaning: Meaning

    /// All of them in order. A number past `UInt32` is no link and is left out.
    package static func all(in formula: String) -> [BracketNumber] {
        var tokens: [FormulaToken]?
        return all(in: formula, tokens: &tokens)
    }

    /// - Parameter found: the tokens of the formula, for another reader of it; nil when they were not needed.
    package static func all(in formula: String, tokens found: inout [FormulaToken]?) -> [BracketNumber] {
        found = nil
        guard RawFormula.mayHoldNumber(formula) else { return [] }
        let tokens = FormulaLexer.tokens(of: formula)
        found = tokens
        let bytes = Array(formula.utf8)
        var result: [BracketNumber] = []
        var token = 0
        var columns = Columns()
        var index = 0
        while index < bytes.count {
            index += 1
            guard bytes[index - 1] == UInt8(ascii: "[") else { continue }
            let start = index
            var number: UInt32? = 0
            while index < bytes.count, let digit = Self.digit(bytes[index]) {
                number = number.flatMap { value in
                    let (product, tooLarge) = value.multipliedReportingOverflow(by: 10)
                    let (sum, overflow) = product.addingReportingOverflow(digit)
                    return tooLarge || overflow ? nil : sum
                }
                index += 1
            }
            guard index > start, index < bytes.count, bytes[index] == UInt8(ascii: "]"), let number else { continue }
            while token < tokens.count, tokens[token].range.upperBound <= start {
                columns.pass(tokens[token], bytes)
                token += 1
            }
            var meaning = token < tokens.count ? meaning(of: start..<index, in: tokens[token]) : .unknown
            if token < tokens.count, tokens[token].kind == .structuredColumn,
                !columns.haveTable || mayBeSheet(bytes, after: index)
            {
                meaning = .unknown
            }
            result.append(BracketNumber(number: number, range: start..<index, meaning: meaning))
        }
        return result
    }

    /// Whether the bracket group a token stands in goes on the name of a table.
    private struct Columns {
        private(set) var haveTable = false
        private var depth = 0
        private var isAfterTable = false

        mutating func pass(_ token: FormulaToken, _ bytes: [UInt8]) {
            if token.kind == .syntax, token.range.count == 1 {
                switch bytes[token.range.lowerBound] {
                case UInt8(ascii: "["):
                    if depth == 0 { haveTable = isAfterTable }
                    depth += 1
                case UInt8(ascii: "]"): depth -= 1
                default: break
                }
            }
            isAfterTable = token.kind == .tableName
        }
    }

    /// After the `]` at `bracket`: `!`, a quote, or a run of name bytes with `!`, blanks of Unicode among them.
    private static func mayBeSheet(_ bytes: [UInt8], after bracket: Int) -> Bool {
        var index = bracket + 1
        guard index < bytes.count else { return false }
        if bytes[index] == UInt8(ascii: "'") { return true }
        let start = index
        while index < bytes.count,
            FormulaLexer.isNameByte(bytes[index]) || (index > start && bytes[index] == UInt8(ascii: ":"))
        { index += 1 }
        return index < bytes.count && bytes[index] == UInt8(ascii: "!")
    }

    private static func meaning(of range: Range<Int>, in token: FormulaToken) -> Meaning {
        guard token.range.lowerBound <= range.lowerBound, token.range.upperBound >= range.upperBound else {
            return .unknown
        }
        return switch token.kind {
        case .externalIndex: .link
        case .string, .structuredColumn: .text
        default: .unknown
        }
    }

    private static func digit(_ byte: UInt8) -> UInt32? {
        let value = byte &- UInt8(ascii: "0")
        return value <= 9 ? UInt32(value) : nil
    }
}
