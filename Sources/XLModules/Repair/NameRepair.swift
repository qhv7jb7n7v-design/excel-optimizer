// Defined names that keep Excel from opening the workbook: 2, 15, 30, 37. A name on a cell without its sheet (13) and a
// function with too many arguments (14) are leftovers so far.

import XLCore
import XLPackage

extension RepairRun {
    static let rulesOfNames: Set<String> = [
        "emptyName", "badAddress", "nameSeparator", "nameWithoutSheet", "argumentCount",
    ]

    /// - Parameter hasLostNames: some name leads to a lost link or a lost column.
    mutating func repairNames(hasLostNames: Bool) async throws {
        guard let main = context.format.mainPart else { return }
        let taken = take(Self.rulesOfNames, of: main)
        guard hasLostNames || !taken.isEmpty else { return }
        let links = try await FormulaSearch.load(from: package, context: context).links
        let pass = NamePass(part: main, links: links ?? [])
        guard try read(main, pass) else {
            for cause in taken.values { leaveAll(cause, .unreadable) }
            if hasLostNames { found.leave(.lostLinks, .unreadable, [.part(main)]) }
            return
        }
        found.add(pass.drafts)
        for (code, reason, name) in pass.leftovers { found.leave(code, reason, [.name(name)]) }
        if hasLostNames, pass.lostCount == 0 { found.leave(.lostLinks, .ambiguous, [.part(main)]) }
        settle(taken, seen: pass.seen)
    }
}

extension FindingCode {
    static let lostLinks = FindingCode(rawValue: "A-08.lostLinks")
    static let lostColumns = FindingCode(rawValue: "A-08.lostColumns")
}

private final class NamePass: RepairPass {
    private static let shared = RepairNames(["workbook", "definedNames", "definedName", "@name"])

    private let part: PartName
    private let links: [Bool]
    private var name = ""
    private var body = ""

    private(set) var drafts: [RepairDraft] = []
    private(set) var leftovers: [(code: FindingCode, reason: ContentLeftover.Reason, name: SensitiveText)] = []
    private(set) var seen: [String: Int] = [:]
    /// Names with a lost link or a lost column.
    private(set) var lostCount = 0

    init(part: PartName, links: [Bool]) {
        self.part = part
        self.links = links
        super.init(Self.shared)
    }

    override func opened(_ element: borrowing XMLStartElement, _ key: String) -> XMLDirective {
        guard key == "definedName" else { return .proceed }
        name = element.text(names.id("@name")) ?? ""
        body = ""
        return .collectText
    }

    override func read(_ text: String, _ key: String, depth: Int) { body = text }

    override func closed(_ key: String, depth: Int) {
        guard key == "definedName" else { return }
        let formula = OpeningFormula(body)
        let seed = FormulaJudge.seed(of: body)
        let hasLostLink = seed.links.contains { FormulaSearch.isLost($0, links) }
        if hasLostLink || seed.hasLostColumn { lostCount += 1 }
        for (rule, isHit) in [
            ("emptyName", body.isEmpty), ("badAddress", formula.hasBadAddress),
            ("nameSeparator", formula.hasSemicolon), ("nameWithoutSheet", formula.hasBareCell),
            ("argumentCount", formula.hasWrongArguments),
        ] where isHit { seen[rule, default: 0] += 1 }

        // what the name meant is lost already: nothing else in it matters
        if body.isEmpty {
            replace(.emptyName, with: "#REF!", loss: .alreadyLost)
        } else if formula.hasBadAddress {
            replace(.nameLostSheet, with: "#REF!", loss: .alreadyLost)
        } else if hasLostLink {
            replace(.nameLostLink, with: "#REF!", loss: .alreadyLost)
        } else {
            if seed.hasLostColumn { leave(.lostColumns) }
            if formula.hasSemicolon {
                if let areas = RepairTexts.areas(body) {
                    replace(.nameSeparator, with: areas, loss: .none)
                } else {
                    leave(.opening("nameSeparator"), .ambiguous)
                }
            }
            if formula.hasBareCell { leave(.opening("nameWithoutSheet")) }
            if formula.hasWrongArguments { leave(.opening("argumentCount")) }
        }
    }

    private var title: SensitiveText { .userName(NameOpening.shown(name)) }

    private func leave(_ code: FindingCode, _ reason: ContentLeftover.Reason = .notSupported) {
        leftovers.append((code, reason, title))
    }

    private func replace(_ kind: FixKind, with text: String, loss: ContentLoss) {
        guard let site = site() else { return leave(.opening("nameSeparator"), .ambiguous) }
        drafts.append(
            RepairDraft(
                kind: kind, place: .name(title), before: body.isEmpty ? nil : .content(body), after: .content(text),
                loss: loss, edits: [ContentEdit(part: part, site: .node(site), operation: .setText(text))]))
    }
}
