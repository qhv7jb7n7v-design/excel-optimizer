// The rules of card A-09 for the names of a workbook: 2, 13, 14, 15, 30. `WorkbookNames` hands every name over.

import XLCore

/// It holds names of the workbook: they go into a report as sensitive texts only.
struct NameOpening: Sendable, Equatable {
    private(set) var facts = OpeningFacts()
    /// The first names of each rule, in the order of the file.
    private(set) var names: [OpeningRule: [String]] = [:]

    /// Whether something is wrong with the name.
    mutating func judge(_ name: String, body: String) -> Bool {
        guard !body.isEmpty else {
            add(.emptyName, name)
            return true
        }
        let formula = OpeningFormula(body)
        if formula.hasBareCell { add(.nameWithoutSheet, name) }
        if formula.hasSemicolon { add(.nameSeparator, name) }
        if formula.hasBadAddress { add(.badAddress, name) }
        if formula.hasWrongArguments { add(.argumentCount, name) }
        if formula.lacksArgument { add(.missingArgument, name) }
        return formula.hasBareCell || formula.hasSemicolon || formula.hasBadAddress || formula.hasWrongArguments
            || formula.lacksArgument
    }

    private mutating func add(_ rule: OpeningRule, _ name: String) {
        facts.add(rule)
        guard names[rule, default: []].count < OpeningHits.kept else { return }
        names[rule, default: []].append(XMLValues.clipped(Self.shown(name)))
    }

    /// `_xlnm.Print_Area` is `Print_Area` in Excel.
    static func shown(_ name: String) -> String {
        let prefix = "_xlnm."
        return name.lowercased().hasPrefix(prefix) ? String(name.dropFirst(prefix.count)) : name
    }
}
