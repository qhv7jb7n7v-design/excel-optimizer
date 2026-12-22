import Synchronization

/// How many values of the XML parts were replaced, by kind (design 2.6, 7: «сколько строк, чисел, имён заменено»).
/// Counted in the one pass of the write, by the rule that decided each value: the plan itself cannot know them,
/// it reads no content before Execution (T10). Every occurrence counts, a repeated value as often as it stands.
package struct ReplacedValues: Sendable, Equatable {
    /// Texts: cells, shared strings, comments, names of people, properties, unknown XML.
    package var texts = 0
    /// Numbers: cell values, numbers of caches and charts.
    package var numbers = 0
    /// Formulas whose strings, numbers or sheet names were replaced (functions and references stay).
    package var formulas = 0
    /// Names: sheet names wherever they stand (`sheet/@name`, sources of pivots), `TitlesOfParts`.
    package var names = 0
    /// Paths, URLs, mail addresses.
    package var locations = 0

    package init() {}

    enum Kind { case text, number, formula, sheetName, location }

    mutating func add(_ kind: Kind) {
        switch kind {
        case .text: texts += 1
        case .number: numbers += 1
        case .formula: formulas += 1
        case .sheetName: names += 1
        case .location: locations += 1
        }
    }

    mutating func add(_ other: ReplacedValues) {
        texts += other.texts
        numbers += other.numbers
        formulas += other.formulas
        names += other.names
        locations += other.locations
    }

    static func kind(_ rule: TextRule) -> Kind {
        switch rule {
        case .cell(let type): type == nil || type == "n" ? .number : .text
        case .number: .number
        case .formula, .vmlSetting: .formula
        case .location: .location
        case .titleOfPart: .sheetName
        case .keep, .text, .header, .author, .customValue, .unknown, .everything, .formatCode: .text
        }
    }

    static func kind(_ rule: AttributeRule, element: String?) -> Kind {
        switch rule {
        case .number: .number
        case .cacheValue: element == "n" ? .number : .text
        case .formula, .fieldFormula: .formula
        case .location: .location
        case .sheetName: .sheetName
        case .text, .date, .unknown, .everything, .encoded, .formatCode, .styleName: .text
        }
    }
}

/// The counts of the last run of a plan: the parts add theirs as they finish, possibly on several threads.
package final class ReplacedValuesOutcome: Sendable {
    private let value = Mutex(ReplacedValues())

    package init() {}

    package var result: ReplacedValues { value.withLock { $0 } }

    func add(_ part: ReplacedValues) {
        value.withLock { $0.add(part) }
    }
}
