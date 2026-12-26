// Causes in the definition of a pivot cache: wrong signs of the types of a field (6), and errors under the names of
// another language (21).

import XLCore
import XLPackage

extension RepairRun {
    /// - Parameter table: a pivot table that shows the cache; nil: no sheet does.
    mutating func repairPivotCache(_ part: PartName, table: PartName?) throws {
        let taken = take(["pivotTypes", "pivotError"], of: part)
        guard !taken.isEmpty else { return }
        let place = try pivotPlace(of: table ?? part)
        let pass = PivotPass(part: part, place: place)
        guard try read(part, pass) else {
            for cause in taken.values { leaveAll(cause, .unreadable) }
            return
        }
        found.add(pass.drafts)
        for rule in pass.leftovers { found.leave(.opening(rule), .ambiguous, [place]) }
        settle(taken, seen: pass.seen)
    }

    /// The pivot table by its name, or the one that shows the cache; the part itself where no table has a name.
    func pivotPlace(of part: PartName) throws -> ContentPlace {
        let graph = context.graph
        let table = graph.relationships.first { $0.source != nil && $0.target == .part(part) }.flatMap { link in
            link.source.flatMap { source in
                graph.parts(of: source, "pivotCacheDefinition").contains(part) ? source : nil
            }
        }
        for candidate in [part, table].compactMap({ $0 }) {
            let root = PivotNamePass()
            if try read(candidate, root), !root.name.isEmpty { return .pivotTable(.userName(root.name)) }
        }
        return place(of: part)
    }
}

private final class PivotNamePass: RepairPass {
    private static let shared = RepairNames(["pivotTableDefinition", "@name"])
    private(set) var name = ""

    init() { super.init(Self.shared) }

    override func opened(_ element: borrowing XMLStartElement, _ key: String) -> XMLDirective {
        name = element.text(names.id("@name")) ?? ""
        return .stop
    }
}

private final class PivotPass: RepairPass {
    /// Everything `sharedItems` says of its values; `count` and `longText` are something else.
    private static let flags = [
        "containsSemiMixedTypes", "containsNonDate", "containsDate", "containsString", "containsBlank",
        "containsMixedTypes", "containsNumber", "containsInteger", "minValue", "maxValue", "minDate", "maxDate",
    ]
    private static let shared = RepairNames(
        ["pivotCacheDefinition", "cacheFields", "cacheField", "sharedItems", "s", "n", "m", "d", "b", "e", "@v"]
            + flags.map { "@" + $0 })

    private struct Items {
        let depth: Int
        let site: [NodeStep]?
        var written: [String: String]
        var hasText = false
        var hasBlank = false
        /// What the list has besides texts, numbers and blanks.
        var hasOther = false
        var numbers = 0
        var allWhole = true
        var least: (value: Double, text: String)?
        var greatest: (value: Double, text: String)?
    }

    private let part: PartName
    private let place: ContentPlace
    private var items: Items?

    private(set) var drafts: [RepairDraft] = []
    private(set) var leftovers: [String] = []
    private(set) var seen: [String: Int] = [:]

    init(part: PartName, place: ContentPlace) {
        self.part = part
        self.place = place
        super.init(Self.shared)
    }

    override func opened(_ element: borrowing XMLStartElement, _ key: String) -> XMLDirective {
        if key == "sharedItems" {
            var written: [String: String] = [:]
            for flag in Self.flags { written[flag] = element.text(names.id("@" + flag)) }
            items = Items(depth: element.depth, site: site(), written: written)
            return .proceed
        }
        guard let depth = items?.depth, element.depth == depth + 1 else { return .proceed }
        switch key {
        case "s": items?.hasText = true
        case "m": items?.hasBlank = true
        case "n": add(number: element.text(names.id("@v")) ?? "")
        case "e":
            items?.hasOther = true
            check(error: element.text(names.id("@v")) ?? "")
        default: items?.hasOther = true
        }
        return .proceed
    }

    private func add(number text: String) {
        items?.numbers += 1
        guard let value = OpeningText.number(text), value.isFinite else {
            // no number: the least and the greatest are not known
            items?.hasOther = true
            items?.allWhole = false
            return
        }
        if value.rounded(.towardZero) != value { items?.allWhole = false }
        if items?.least.map({ value < $0.value }) ?? true { items?.least = (value, text) }
        if items?.greatest.map({ value > $0.value }) ?? true { items?.greatest = (value, text) }
    }

    /// 21
    private func check(error: String) {
        guard CellError.isUnknown(error) else { return }
        seen["pivotError", default: 0] += 1
        guard let better = RepairTexts.foreignErrors[error], let site = site() else {
            return leftovers.append("pivotError")
        }
        drafts.append(
            RepairDraft(
                kind: .pivotError, place: place, before: .content(error), after: .content(better), loss: .none,
                edits: [
                    ContentEdit(part: part, site: .node(site), operation: .setAttribute(XMLName(nil, "v"), better))
                ]))
    }

    private static let numberSigns = ["containsNumber", "containsInteger", "minValue", "maxValue"]

    override func closed(_ key: String, depth: Int) {
        guard let items, items.depth == depth else { return }
        self.items = nil
        let hasValues = items.hasText || items.hasBlank || items.hasOther || items.numbers > 0
        let mixesDates = Self.mixesDates(items.written)
        guard mixesDates || hasValues && isWrong(items) else { return }
        seen["pivotTypes", default: 0] += 1
        let right: [String: String]
        if !hasValues {
            // Excel names only the dates of a field with dates and numbers
            right = items.written.filter { !Self.numberSigns.contains($0.key) }
        } else {
            // with the dates in a list the same change does not help (experiment 135-a), and what does is not known
            guard !items.hasOther else { return leftovers.append("pivotTypes") }
            right = signs(of: items)
        }
        guard let site = items.site else { return leftovers.append("pivotTypes") }
        let edits = Self.flags.compactMap { flag -> ContentEdit? in
            guard right[flag] != items.written[flag] else { return nil }
            return ContentEdit(part: part, site: .node(site), operation: .setAttribute(XMLName(nil, flag), right[flag]))
        }
        guard !edits.isEmpty else { return leftovers.append("pivotTypes") }
        drafts.append(RepairDraft(kind: .pivotTypes, place: place, loss: .none, edits: edits))
    }

    /// As rule 6 of card A-09 judges it.
    private func isWrong(_ items: Items) -> Bool {
        func flag(_ name: String, default absent: Bool = false) -> Bool {
            Self.flag(name, items.written, default: absent)
        }
        let hasText = flag("containsString", default: true)
        if !flag("containsSemiMixedTypes", default: true), hasText || flag("containsBlank") { return true }
        if flag("containsMixedTypes"), !hasText, !flag("containsDate") { return true }
        return flag("containsNumber") && !flag("containsInteger") && items.numbers > 0 && items.allWhole
    }

    /// The other part of rule 6: dates next to the bounds of numbers, with a list of values and without. The sign
    /// `containsNumber` alone is no cause (experiment 133-a).
    private static func mixesDates(_ written: [String: String]) -> Bool {
        flag("containsDate", written)
            && ["minValue", "maxValue"].contains { written[$0]?.isEmpty == false }
    }

    private static func flag(_ name: String, _ written: [String: String], default absent: Bool = false) -> Bool {
        guard let text = written[name], !text.isEmpty else { return absent }
        return XMLValues.boolean(text) ?? false
    }

    /// What Excel writes for a field with texts, numbers and blanks (ECMA-376 Part 1, 18.10.1.90). An attribute with
    /// its default value is left out.
    private func signs(of items: Items) -> [String: String] {
        var signs: [String: String] = [:]
        if !items.hasText {
            if !items.hasBlank { signs["containsSemiMixedTypes"] = "0" }
            signs["containsString"] = "0"
        }
        if items.hasBlank { signs["containsBlank"] = "1" }
        guard items.numbers > 0 else { return signs }
        if items.hasText { signs["containsMixedTypes"] = "1" }
        signs["containsNumber"] = "1"
        if items.allWhole { signs["containsInteger"] = "1" }
        signs["minValue"] = items.least?.text
        signs["maxValue"] = items.greatest?.text
        return signs
    }
}
