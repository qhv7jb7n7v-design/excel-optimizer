import XLCore
import XLPackage

/// What RANGE-003 may do with rules of a type (RANGE-003, 2.1).
enum ConditionalRuleClass: UInt8, Sendable {
    /// The result depends on the cell alone: duplicates are merged (2.4).
    case cell
    /// The result depends on the whole range, the format is a `dxf`: only an exact copy goes (2.5).
    case range
    /// The result depends on the whole range and draws by itself: never touched, only counted.
    case drawing

    /// nil: an unknown type.
    init?(type: String) {
        switch type {
        case "expression", "cellIs", "containsText", "notContainsText", "beginsWith", "endsWith", "containsBlanks",
            "notContainsBlanks", "containsErrors", "notContainsErrors", "timePeriod":
            self = .cell
        case "duplicateValues", "uniqueValues", "top10", "aboveAverage": self = .range
        case "colorScale", "dataBar", "iconSet": self = .drawing
        default: return nil
        }
    }
}

/// Rules of ONE sheet with equal keys are the same rule in every cell where both apply (RANGE-003, 2.2).
///
/// For `.cell` that makes them duplicates. For `.range` and `.drawing` the key leaves the cells out: such rules are
/// copies only if their ranges also hold the same cells, which the caller compares.
struct ConditionalRuleKey: Hashable, Sendable {
    let ruleClass: ConditionalRuleClass
    /// A formula refers to a row (a column) relative to the base cell: a merge must not move the base along this
    /// axis (`baseCellMoves`). Follows from `bytes`.
    let usesRelativeRows: Bool
    let usesRelativeColumns: Bool
    /// Bytes, not a `String`: strings that differ in Unicode normalization only are equal in Swift, not in Excel.
    private let bytes: [UInt8]

    /// Why a rule is never compared, not even counted among the duplicates (RANGE-003, 2.2).
    enum Refusal: String, Sendable, CaseIterable {
        case unknownType
        /// The rule belongs to a pivot table, or it is not known which rules do.
        case pivot
        /// `extLst`, or markup nobody knows.
        case `extension`
        case randomFunction
        /// Anything whose references are not certain: external and structured ones, unknown characters.
        case unreadableFormula
    }

    enum Outcome: Sendable, Equatable {
        case key(ConditionalRuleKey)
        case refused(Refusal)
    }

    fileprivate init(ruleClass: ConditionalRuleClass, bytes: KeyBytes) {
        self.ruleClass = ruleClass
        usesRelativeRows = bytes.usesRelativeRows
        usesRelativeColumns = bytes.usesRelativeColumns
        self.bytes = bytes.bytes
    }
}

/// Makes the keys. One maker serves all sheets of a workbook; keys of different makers must not be compared.
struct ConditionalRuleKeyMaker: Sendable {
    private let formats: DifferentialFormats
    /// By `dxfId`: the number of the first format with the same content.
    private let firstEqual: [Int]

    init(formats: DifferentialFormats) {
        self.formats = formats
        var first: [[UInt8]: Int] = [:]
        firstEqual = formats.contents.enumerated().map { index, content in
            guard let content else { return index }
            let bytes = Array(content.utf8)
            if let known = first[bytes] { return known }
            first[bytes] = index
            return index
        }
    }

    /// - Parameter pivotPriorities: the priorities the pivot tables of the sheet name (`KeepAreas`); nil if they are
    ///   not all known.
    func outcome(
        of rule: ConditionalRule, in block: ConditionalBlock, pivotPriorities: Set<Int>?
    ) -> ConditionalRuleKey.Outcome {
        guard let ruleClass = ConditionalRuleClass(type: rule.type) else { return .refused(.unknownType) }
        guard !block.isPivot, let pivotPriorities, !pivotPriorities.contains(rule.priority) else {
            return .refused(.pivot)
        }
        guard !block.hasExtension, !rule.hasExtension else { return .refused(.extension) }
        guard let base = block.base else { return .refused(.unreadableFormula) }

        var key = KeyBytes()
        key.append(rule.type)
        let attributes = rule.attributes.compactMap(Self.normalized).sorted { $0.name < $1.name }
        key.append(attributes.count)
        for attribute in attributes {
            key.append(attribute.name)
            if attribute.name == "dxfId" {
                append(dxfId: attribute.value, to: &key)
            } else {
                key.append(attribute.value)
            }
        }
        key.append(rule.children)
        key.append(rule.formulas.count)
        var refusal: ConditionalRuleKey.Refusal?
        for formula in rule.formulas {
            // a random function in any formula names the reason, as in the reference
            switch key.append(formula: formula, base: base) {
            case .randomFunction?: return .refused(.randomFunction)
            case let other?: refusal = other
            case nil: break
            }
        }
        if let refusal { return .refused(refusal) }
        return .key(ConditionalRuleKey(ruleClass: ruleClass, bytes: key))
    }

    /// Defaults of CT_CfRule (ECMA-376 Part 1, §18.3.1.10): written out they equal a missing attribute.
    private static let defaults = [
        "aboveAverage": true, "bottom": false, "equalAverage": false, "percent": false, "stopIfTrue": false,
    ]

    /// nil: the attribute says what its absence says. A value that cannot be read stays as it is.
    private static func normalized(_ attribute: ConditionalRule.Attribute) -> ConditionalRule.Attribute? {
        guard let byDefault = defaults[attribute.name], let value = XMLValues.boolean(attribute.value) else {
            return attribute
        }
        return value == byDefault ? nil : ConditionalRule.Attribute(name: attribute.name, value: value ? "1" : "0")
    }

    private func append(dxfId: String, to key: inout KeyBytes) {
        // two numbers of one unreadable format are the same number: `firstEqual` holds it as it is
        if let number = XMLValues.uint32(dxfId).map({ Int($0) }), firstEqual.indices.contains(number) {
            key.append(tag: .format)
            key.append(firstEqual[number])
        } else {
            key.append(tag: .unknownFormat)
            key.append(dxfId)
        }
    }
}

/// A text that reads in one way only: numbers have a fixed size, texts carry their length.
private struct KeyBytes {
    enum Tag: UInt8 {
        case end, text, cell, column, row, relative, absolute, format, unknownFormat
    }

    private(set) var bytes: [UInt8] = []
    private(set) var usesRelativeRows = false
    private(set) var usesRelativeColumns = false

    mutating func append(tag: Tag) { bytes.append(tag.rawValue) }

    mutating func append(_ number: Int) {
        withUnsafeBytes(of: Int64(number).littleEndian) { bytes.append(contentsOf: $0) }
    }

    mutating func append(_ text: String) { append(Array(text.utf8)[...]) }

    private mutating func append(_ text: ArraySlice<UInt8>) {
        append(text.count)
        bytes.append(contentsOf: text)
    }

    // MARK: formulas

    /// The formula with its references measured from `base`: equal bytes, equal formula in every cell. There is no
    /// wrap around the edge of the sheet: one column to the left is not 16 383 to the right.
    mutating func append(formula: String, base: XMLCellAddress) -> ConditionalRuleKey.Refusal? {
        let text = Array(formula.utf8)
        let tokens = FormulaLexer.tokens(of: formula)
        if tokens.contains(where: { Self.isRandom($0, in: text) }) { return .randomFunction }

        var quotes = 0
        var pending = 0..<0  // text not written yet: everything between two references
        for (index, token) in tokens.enumerated() {
            let part = text[token.range]
            switch token.kind {
            case .reference:
                guard let reference = Reference(part) else { return .unreadableFormula }
                flush(&pending, of: text)
                append(reference, base: base)
                continue
            case .other, .externalIndex, .externalPath, .tableName, .structuredColumn:
                return .unreadableFormula
            case .definedName, .function:
                // `$` is only for references: this one could not be read
                if part.contains(Self.dollar) { return .unreadableFormula }
            case .syntax:
                if part.contains(UInt8(ascii: "[")) { return .unreadableFormula }
                if part.elementsEqual([UInt8(ascii: "\"")]) { quotes += 1 }
            case .op where part.elementsEqual([UInt8(ascii: ":")]):
                if Self.isUnclearRange(tokens, at: index, in: text) { return .unreadableFormula }
            default: break
            }
            pending = (pending.isEmpty ? token.range.lowerBound : pending.lowerBound)..<token.range.upperBound
        }
        // a string that never ends
        guard quotes.isMultiple(of: 2) else { return .unreadableFormula }
        flush(&pending, of: text)
        append(tag: .end)
        return nil
    }

    private static let dollar = UInt8(ascii: "$")

    private mutating func flush(_ pending: inout Range<Int>, of text: [UInt8]) {
        guard !pending.isEmpty else { return }
        append(tag: .text)
        append(text[pending])
        pending = 0..<0
    }

    private mutating func append(_ reference: Reference, base: XMLCellAddress) {
        switch (reference.row, reference.column) {
        case (_?, _?): append(tag: .cell)
        case (_, nil): append(tag: .row)
        case (nil, _): append(tag: .column)
        }
        if let row = reference.row {
            append(row, base: base.row)
            if !row.isAbsolute { usesRelativeRows = true }
        }
        if let column = reference.column {
            append(column, base: base.column)
            if !column.isAbsolute { usesRelativeColumns = true }
        }
    }

    private mutating func append(_ axis: Reference.Axis, base: Int) {
        append(tag: axis.isAbsolute ? .absolute : .relative)
        append(axis.isAbsolute ? axis.number : axis.number - base)
    }

    /// Two random draws are not one. The prefix (`_xlfn.`) does not matter; a name is taken for a call with a blank
    /// before its bracket.
    private static func isRandom(_ token: FormulaToken, in text: [UInt8]) -> Bool {
        guard token.kind == .function || token.kind == .definedName else { return false }
        let name = text[token.range]
        let start = name.lastIndex(of: UInt8(ascii: ".")).map { $0 + 1 } ?? name.startIndex
        return ["RAND", "RANDBETWEEN", "RANDARRAY"].contains(
            String(decoding: name[start...], as: UTF8.self).uppercased())
    }

    /// `A :C`, `1: 3`, `A1:B`: an end that may be a column or a row the lexer did not take for one.
    private static func isUnclearRange(_ tokens: [FormulaToken], at colon: Int, in text: [UInt8]) -> Bool {
        let before = tokens[..<colon].last { $0.kind != .whitespace }
        let after = tokens[(colon + 1)...].first { $0.kind != .whitespace }
        return [before, after].contains { end in
            guard let end else { return true }
            return end.kind == .number || (end.kind == .definedName && Reference(text[end.range]) != nil)
        }
    }
}

/// `$A$1`, or an end of `A:C` or `1:3`.
private struct Reference {
    struct Axis {
        let isAbsolute: Bool
        let number: Int
    }

    private(set) var row: Axis?
    private(set) var column: Axis?

    /// nil: anything else, off the sheet, or a row with leading zeros, which Excel does not write.
    init?(_ text: ArraySlice<UInt8>) {
        var rest = text
        var isAbsolute = Self.takeDollar(&rest)
        let letters = rest.prefix { Self.letter($0) != nil }
        if !letters.isEmpty {
            guard letters.count <= 3 else { return nil }
            let number = letters.reduce(0) { $0 * 26 + (Self.letter($1) ?? 0) }
            guard number <= XMLCellAddress.maxColumn else { return nil }
            column = Axis(isAbsolute: isAbsolute, number: number)
            rest = rest.dropFirst(letters.count)
            if rest.isEmpty { return }
            isAbsolute = Self.takeDollar(&rest)
        }
        guard let first = rest.first, first != UInt8(ascii: "0"), rest.count <= 7,
            rest.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") })
        else { return nil }
        let number = rest.reduce(0) { $0 * 10 + Int($1 - UInt8(ascii: "0")) }
        guard number <= XMLCellAddress.maxRow else { return nil }
        row = Axis(isAbsolute: isAbsolute, number: number)
    }

    private static func takeDollar(_ text: inout ArraySlice<UInt8>) -> Bool {
        guard text.first == UInt8(ascii: "$") else { return false }
        text = text.dropFirst()
        return true
    }

    /// 1…26 for a letter of either case.
    private static func letter(_ byte: UInt8) -> Int? {
        let upper = byte & 0xDF
        return upper >= UInt8(ascii: "A") && upper <= UInt8(ascii: "Z") ? Int(upper - UInt8(ascii: "A")) + 1 : nil
    }
}
