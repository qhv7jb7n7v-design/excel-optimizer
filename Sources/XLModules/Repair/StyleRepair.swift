// Causes in the styles: 3, 9, 10, 25 and K4.

import XLCore
import XLPackage

extension RepairRun {
    static let rulesOfStyles: Set<String> = [
        "numberFormat", "longFontName", "fontSize", "elementOrder", "lostFormatPart",
    ]

    mutating func repairStyles() async throws {
        guard let part = try await StyleOpening.load(from: package, context: context).part else { return }
        let taken = take(Self.rulesOfStyles, of: part)
        guard !taken.isEmpty else { return }
        // what is not in the lists may be in others
        let reason = try taken["lostFormatPart"].flatMap { _ in try search.look(for: .styles, besides: [part]).reason }
        let pass = StylePass(part: part)
        guard try read(part, pass) else {
            for cause in taken.values { leaveAll(cause, .unreadable) }
            return
        }
        if let reason, let cause = taken["lostFormatPart"] { leaveAll(cause, reason) }
        pass.finish(repairsLists: taken["lostFormatPart"] != nil && reason == nil)
        found.add(pass.drafts)
        for (rule, reason) in pass.leftovers { found.leave(.opening(rule), reason, [.part(part)]) }
        settle(taken.filter { reason == nil || $0.key != "lostFormatPart" }, seen: pass.seen)
    }

    /// How many formats of rules there are, or why nobody can tell.
    func formatCount() async throws -> (count: Int?, reason: ContentLeftover.Reason) {
        let part = try await StyleOpening.load(from: package, context: context).part
        guard let part else { return (nil, .ambiguous) }
        if let reason = try search.look(for: .styles, besides: [part]).reason { return (nil, reason) }
        let pass = RuleFormatPass()
        guard try read(part, pass) else { return (nil, .unreadable) }
        return (pass.isClear ? pass.count : nil, .ambiguous)
    }
}

/// The formats of rules, and whether something in the styles is of a name we do not know: it may be one.
private final class RuleFormatPass: RepairPass {
    private static let shared = RepairNames(["styleSheet", "dxf"] + StylePass.sections)
    private(set) var count = 0
    private(set) var isClear = true

    init() { super.init(Self.shared) }

    override func opened(_ element: borrowing XMLStartElement, _ key: String) -> XMLDirective {
        switch element.depth {
        case 0: if key != "styleSheet" { isClear = false }
        case 1:
            if !StylePass.sections.contains(key) { isClear = false }
            return key == "dxfs" ? .proceed : .skipChildren
        default:
            if key == "dxf" { count += 1 } else { isClear = false }
            return .skipChildren
        }
        return .proceed
    }
}

private final class StylePass: RepairPass {
    /// The children of `styleSheet` in their order (ECMA-376 Part 1, 18.8.39).
    fileprivate static let sections = [
        "numFmts", "fonts", "fills", "borders", "cellStyleXfs", "cellXfs", "cellStyles", "dxfs", "tableStyles",
        "colors",
        "extLst",
    ]
    /// The children of `dxf` in their order (18.8.14).
    private static let formatParts = ["font", "numFmt", "fill", "alignment", "border", "protection", "extLst"]
    private static let shared = RepairNames(
        ["styleSheet"] + sections + formatParts.dropLast()
            + [
                "xf", "cellStyle", "dxf", "name", "sz", "@val", "@formatCode", "@fontId", "@fillId", "@borderId",
                "@xfId", "@builtinId", "@count",
            ])
    private static let lists = [("fonts", "@fontId"), ("fills", "@fillId"), ("borders", "@borderId")]

    private struct Size {
        let font: Int
        let value: String?
        let site: [NodeStep]?
    }

    private struct Number {
        let list: Int
        let value: String
        let site: [NodeStep]?
    }

    private let part: PartName
    private var section = ""
    private var order = RepairOrder([])

    // for rule 10
    private var sizes: [Int: String] = [:]
    private var wrongSizes: [Size] = []
    /// -1 here and in `normalStyle`: something else than a number, so nobody knows the font.
    private var styleFonts: [Int: Int] = [-1: -1]
    private var normalStyle: Int?

    // for K4
    /// The children of the three lists; nil: the list is not there.
    private var counts: [Int?] = [nil, nil, nil]
    private var listSites: [[NodeStep]?] = [nil, nil, nil]
    /// `count` as it is written.
    private var listCounts: [String?] = [nil, nil, nil]
    private var numbers: [Number] = []
    private var sectionNames: [String] = []
    private var hasFormats = false

    private(set) var drafts: [RepairDraft] = []
    private(set) var leftovers: [(rule: String, reason: ContentLeftover.Reason)] = []
    private(set) var seen: [String: Int] = [:]

    init(part: PartName) {
        self.part = part
        super.init(Self.shared)
    }

    override func opened(_ element: borrowing XMLStartElement, _ key: String) -> XMLDirective {
        switch element.depth {
        case 1:
            section = key
            sectionNames.append(key)
            if let list = Self.lists.firstIndex(where: { $0.0 == key }) {
                counts[list] = 0
                listSites[list] = site()
                listCounts[list] = element.text(names.id("@count"))
            }
            if key == "cellStyleXfs" { hasFormats = true }
        case 2:
            if let list = Self.lists.firstIndex(where: { $0.0 == section }) { counts[list] = (counts[list] ?? 0) + 1 }
            startItem(element, key)
        case 3 where section == "fonts" && key == "name": check(fontName: element)
        case 3 where section == "fonts" && key == "sz": check(fontSize: element)
        case 3 where section == "dxfs": order.add(key)
        default: break
        }
        return .proceed
    }

    private func startItem(_ element: borrowing XMLStartElement, _ key: String) {
        switch section {
        case "numFmts": check(format: element)
        case "dxfs": order = RepairOrder(Self.formatParts)
        case "cellStyles":
            guard normalStyle == nil, key == "cellStyle", element.text(names.id("@builtinId")) == "0" else { return }
            normalStyle = element.text(names.id("@xfId")).map { RepairTexts.index($0) ?? -1 }
        case "cellStyleXfs", "cellXfs":
            guard key == "xf" else { return }
            hasFormats = true
            if section == "cellStyleXfs" {
                styleFonts[index] = element.text(names.id("@fontId")).map { RepairTexts.index($0) ?? -1 } ?? 0
            }
            for (list, attribute) in Self.lists.map(\.1).enumerated() {
                guard let value = element.text(names.id(attribute)), let number = OpeningText.number(value),
                    number >= Double(max(1, counts[list] ?? 0))
                else { continue }
                // lists out of their order may still follow: judged at the end
                numbers.append(Number(list: list, value: value, site: site()))
            }
        default: break
        }
    }

    override func closed(_ key: String, depth: Int) {
        guard depth == 2, section == "dxfs", let sorted = order.sorted else { return }
        seen["elementOrder", default: 0] += 1
        add(.elementOrder, rule: "elementOrder", before: nil, after: nil, loss: .none, site()) {
            .reorder(sorted)
        }
    }

    // MARK: rules

    private func check(format: borrowing XMLStartElement) {
        guard let code = format.text(names.id("@formatCode")), StyleOpeningCheck.hasOpenQuote(code) else { return }
        seen["numberFormat", default: 0] += 1
        guard let better = RepairTexts.numberFormat(code) else { return leftovers.append(("numberFormat", .ambiguous)) }
        add(
            .numberFormat, rule: "numberFormat", before: .content(code), after: .content(better), loss: .noticeable,
            site()
        ) { .setAttribute(XMLName(nil, "formatCode"), better) }
    }

    private func check(fontName: borrowing XMLStartElement) {
        guard let name = fontName.text(names.id("@val")), OpeningText.length(of: name) > 31 else { return }
        seen["longFontName", default: 0] += 1
        let better = RepairTexts.fontName(name)
        add(
            .longFontName, rule: "longFontName", before: .content(name), after: .content(better), loss: .noticeable,
            site()
        ) { .setAttribute(XMLName(nil, "val"), better) }
    }

    private static func isSize(_ value: String?) -> Bool {
        OpeningText.number(value).map { 1...409.55 ~= $0 } ?? false
    }

    private func check(fontSize: borrowing XMLStartElement) {
        guard let number = site(at: 2)?.last?.index else { return }
        let value = fontSize.text(names.id("@val"))
        if let value, Self.isSize(value) {
            if sizes[number] == nil { sizes[number] = value }
        } else {
            wrongSizes.append(Size(font: number, value: value, site: site()))
        }
    }

    func finish(repairsLists: Bool) {
        // one count for a font, however many sizes it has
        seen["fontSize"] = Set(wrongSizes.map(\.font)).count
        let main = sizes[normalStyle.flatMap { styleFonts[$0] } ?? 0]
        for size in wrongSizes {
            guard let main else {
                leftovers.append(("fontSize", .ambiguous))
                continue
            }
            add(
                .fontSize, rule: "fontSize", before: .content(size.value ?? ""), after: .content(main),
                loss: .noticeable, size.site
            ) { .setAttribute(XMLName(nil, "val"), main) }
        }
        if repairsLists { repairLists() }
    }

    private func repairLists() {
        // a list of a name we do not know may be the one that is not there
        guard !sectionNames.contains("") else { return leftovers.append(("lostFormatPart", .ambiguous)) }
        for number in numbers {
            guard let value = OpeningText.number(number.value), value >= Double(max(1, counts[number.list] ?? 0)) else {
                continue
            }
            seen["lostFormatPart", default: 0] += 1
            let attribute = String(Self.lists[number.list].1.dropFirst())
            add(
                .cellFont, rule: "lostFormatPart", before: nil, after: nil, loss: .noticeable, number.site
            ) { .setAttribute(XMLName(nil, attribute), "0") }
        }
        guard hasFormats else { return }
        for (list, name) in Self.lists.map(\.0).enumerated() where (counts[list] ?? 0) == 0 {
            seen["lostFormatPart", default: 0] += 1
            guard let item = Self.item(of: name) else { continue }
            if counts[list] != nil {
                add(.cellFont, rule: "lostFormatPart", before: nil, after: nil, loss: .noticeable, listSites[list]) {
                    .insert(item, before: 0)
                }
                setCount(of: list)
            } else if let element = SmallElement(Self.main(name), [.init(XMLName(nil, "count"), "1")], children: [item])
            {
                let rank = Self.sections.firstIndex(of: name) ?? 0
                let before = sectionNames.lastIndex { Self.sections.firstIndex(of: $0).map { $0 < rank } ?? false }
                add(.cellFont, rule: "lostFormatPart", before: nil, after: nil, loss: .noticeable, []) {
                    .insert(element, before: before.map { $0 + 1 } ?? 0)
                }
            }
        }
    }

    /// The list is not empty any more: its count goes with the last fix.
    private func setCount(of list: Int) {
        guard listCounts[list] != "1", let site = listSites[list], !drafts.isEmpty else { return }
        drafts[drafts.count - 1].edits
            .append(ContentEdit(part: part, site: .node(site), operation: .setAttribute(XMLName(nil, "count"), "1")))
    }

    private static func main(_ name: String) -> XMLName { XMLName(.spreadsheetML, name) }

    private static func item(of list: String) -> SmallElement? {
        switch list {
        case "fonts": SmallElement(main("font"))
        case "borders": SmallElement(main("border"))
        default:
            SmallElement(main("patternFill"), [.init(XMLName(nil, "patternType"), "none")])
                .flatMap { SmallElement(main("fill"), children: [$0]) }
        }
    }

    private func add(
        _ kind: FixKind, rule: String, before: SensitiveText?, after: SensitiveText?, loss: ContentLoss,
        _ site: [NodeStep]?, _ operation: () -> ContentOperation
    ) {
        guard let site else { return leftovers.append((rule, .ambiguous)) }
        drafts.append(
            RepairDraft(
                kind: kind, place: .part(part), before: before, after: after, loss: loss,
                edits: [ContentEdit(part: part, site: .node(site), operation: operation())]))
    }
}
