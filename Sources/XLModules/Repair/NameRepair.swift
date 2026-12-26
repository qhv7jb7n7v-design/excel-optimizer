// Defined names that keep Excel from opening the workbook: 2, 13, 14, 15, 30, 37.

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
        let reason = hasLostNames ? try whyLinksMayBeThere() : nil
        let pass = NamePass(part: main, links: links ?? [], reason: reason)
        guard try read(main, pass) else {
            for cause in taken.values { leaveAll(cause, .unreadable) }
            if hasLostNames { found.leave(.lostLinks, .unreadable, [.part(main)]) }
            return
        }
        found.add(pass.drafts)
        if !pass.bare.isEmpty { try nameSheets(of: pass.bare, in: main) }
        for (code, reason, name) in pass.leftovers { found.leave(code, reason, [.name(name)]) }
        if hasLostNames, pass.lostCount == 0 { found.leave(.lostLinks, .ambiguous, [.part(main)]) }
        settle(taken, seen: pass.seen)
    }

    /// The parts of other workbooks that no number leads to may be the ones a name means. nil: there are none, and the
    /// list of links has nothing we do not understand.
    private func whyLinksMayBeThere() throws -> ContentLeftover.Reason? {
        guard let main = context.format.mainPart else { return .ambiguous }
        let pass = LinkListPass()
        guard try read(main, pass) else { return .unreadable }
        var used: Set<PartName> = []
        for id in pass.ids {
            guard let id, let relationship = context.graph.relationship(from: main, id: id) else { return .ambiguous }
            switch relationship.target {
            case .part(let part) where relationship.kind.rawValue == "externalLink": used.insert(part)
            case .missingPart: break
            default: return .ambiguous
            }
        }
        guard pass.isClear else { return .ambiguous }
        return try search.look(for: .link, besides: used).reason
    }
}

/// The list of other workbooks.
private final class LinkListPass: RepairPass {
    private static let shared = RepairNames(["workbook", "externalReferences", "externalReference", "@r:id"])
    private(set) var ids: [String?] = []
    private(set) var isClear = true

    init() { super.init(Self.shared) }

    override func opened(_ element: borrowing XMLStartElement, _ key: String) -> XMLDirective {
        switch element.depth {
        case 0: return .proceed
        case 1: return key == "externalReferences" ? .proceed : .skipChildren
        default:
            if key == "externalReference" { ids.append(element.text(names.id("@r:id"))) } else { isClear = false }
            return .skipChildren
        }
    }
}

extension FindingCode {
    static let lostLinks = FindingCode(rawValue: "A-08.lostLinks")
    static let lostColumns = FindingCode(rawValue: "A-08.lostColumns")
}

/// A name on a cell without its sheet (13): each sheet reads there the cell of its own.
struct BareName {
    let number: Int
    let name: String
    let body: String
    /// The body as it has to be, but for the sheet.
    let better: RepairFormula
    let offsets: [Int]
    let site: [NodeStep]
    /// `localSheetId`.
    let sheet: String?
    let attributes: [SmallElement.Attribute]
}

private final class NamePass: RepairPass {
    private static let shared = RepairNames(["workbook", "definedNames", "definedName", "@name", "@localSheetId"])

    private let part: PartName
    private let links: [Bool]
    /// Why a link that no number leads to is not lost for sure.
    private let reason: ContentLeftover.Reason?
    private var name = ""
    private var body = ""
    private var number = -1
    private var sheet: String?
    /// nil: one of them has a name that cannot be written again.
    private var attributes: [SmallElement.Attribute]?

    private(set) var drafts: [RepairDraft] = []
    private(set) var bare: [BareName] = []
    private(set) var leftovers: [(code: FindingCode, reason: ContentLeftover.Reason, name: SensitiveText)] = []
    private(set) var seen: [String: Int] = [:]
    /// Names with a lost link or a lost column.
    private(set) var lostCount = 0

    init(part: PartName, links: [Bool], reason: ContentLeftover.Reason?) {
        self.part = part
        self.reason = reason
        self.links = links
        super.init(Self.shared)
    }

    override func opened(_ element: borrowing XMLStartElement, _ key: String) -> XMLDirective {
        guard key == "definedName", element.depth == 2, self.key(at: 1) == "definedNames" else { return .proceed }
        name = element.text(names.id("@name")) ?? ""
        body = ""
        number += 1
        sheet = element.text(names.id("@localSheetId"))
        var known: [SmallElement.Attribute]? = []
        element.forEachNamedAttribute { local, namespace, value in
            if namespace == nil {
                known?.append(.init(XMLName(nil, local), value))
            } else if namespace != "http://www.w3.org/XML/1998/namespace" {
                known = nil
            }
        }
        attributes = known
        return .collectText
    }

    override func read(_ text: String, _ key: String, depth: Int) { body = text }

    override func closed(_ key: String, depth: Int) {
        guard key == "definedName", depth == 2, self.key(at: 1) == "definedNames" else { return }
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
        if body.isEmpty, childCount > 0 {
            leave(.opening("emptyName"), .ambiguous)
        } else if body.isEmpty {
            replace(.emptyName, with: "#REF!", loss: .alreadyLost)
        } else if formula.hasBadAddress {
            replace(.nameLostSheet, with: "#REF!", loss: .alreadyLost)
        } else if hasLostLink, let reason {
            leave(.lostLinks, reason)
        } else if hasLostLink {
            replace(.nameLostLink, with: "#REF!", loss: .alreadyLost)
        } else {
            if seed.hasLostColumn { leave(.lostColumns) }
            correct(formula)
        }
    }

    /// One element, one edit: two causes in one name are corrected together.
    private func correct(_ formula: OpeningFormula) {
        var text = body
        // a name has no value of its own: it would change in the cells that use it
        if formula.hasWrongArguments { leave(.opening("argumentCount")) }
        if formula.hasSemicolon {
            guard let areas = RepairTexts.areas(body) else {
                leave(.opening("nameSeparator"), .ambiguous)
                if formula.hasBareCell { leave(.opening("nameWithoutSheet"), .ambiguous) }
                return
            }
            text = areas
        }
        if formula.hasBareCell {
            let better = RepairFormula(text)
            guard case .found(let offsets) = better.bareCells, let site = site(), let attributes else {
                return leave(.opening("nameWithoutSheet"), .ambiguous)
            }
            bare.append(
                BareName(
                    number: number, name: name, body: body, better: better, offsets: offsets, site: site,
                    sheet: sheet, attributes: attributes))
        } else if text != body {
            replace(.nameSeparator, with: text, loss: .none)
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

// MARK: 13

/// Which names stand in the bodies of others, and on which sheets there is a name of that spelling already.
private final class NameWords: RepairPass {
    private static let shared = RepairNames(["workbook", "definedNames", "definedName", "@name", "@localSheetId"])

    private let wanted: [(number: Int, key: [UInt8])]
    private var number = -1
    private(set) var isUsed: Set<Int> = []
    /// By the key of the name; nil: a sheet nobody can tell.
    private(set) var sheets: [[UInt8]: Set<Int?>] = [:]

    init(_ names: [BareName]) {
        wanted = names.map { ($0.number, SheetRenames.fold($0.name)) }
        super.init(Self.shared)
    }

    override func opened(_ element: borrowing XMLStartElement, _ key: String) -> XMLDirective {
        guard key == "definedName", element.depth == 2, self.key(at: 1) == "definedNames" else { return .proceed }
        number += 1
        let name = SheetRenames.fold(element.text(names.id("@name")) ?? "")
        if let sheet = element.text(names.id("@localSheetId")), wanted.contains(where: { $0.key == name }) {
            sheets[name, default: []].insert(RepairTexts.index(sheet))
        }
        return .collectText
    }

    override func read(_ text: String, _ key: String, depth: Int) {
        for name in wanted where name.number != number && !isUsed.contains(name.number) {
            if RepairTexts.hasWord(text, name.key) { isUsed.insert(name.number) }
        }
    }
}

extension RepairRun {
    /// One name for all sheets becomes a name on each of them. Only where every use of it stands on a sheet with cells.
    private mutating func nameSheets(of names: [BareName], in main: PartName) throws {
        let code = FindingCode.opening("nameWithoutSheet")
        let words = NameWords(names)
        guard try read(main, words) else {
            return found.leave(code, .unreadable, names.map { .name(.userName(NameOpening.shown($0.name))) })
        }
        let used = try usedOutsideSheets(names)
        var drafts: [RepairDraft] = []
        for name in names {
            let place = ContentPlace.name(.userName(NameOpening.shown(name.name)))
            guard !words.isUsed.contains(name.number), !used.contains(name.number) else {
                found.leave(code, .unknownMention, [place])
                continue
            }
            let taken = words.sheets[SheetRenames.fold(name.name)] ?? []
            guard let (edits, after) = edits(for: name, in: main, taken) else {
                found.leave(code, .ambiguous, [place])
                continue
            }
            drafts.append(
                RepairDraft(
                    kind: .nameWithoutSheet, place: place, before: .content(name.body), after: .content(after),
                    loss: .noticeable, edits: edits))
        }
        found.add(drafts)
    }

    private func edits(
        for name: BareName, in main: PartName, _ taken: Set<Int?>
    ) -> (edits: [ContentEdit], after: String)? {
        let entries = context.sheets.entries
        func text(_ entry: SheetEntry) -> String? {
            guard case .value(let title) = entry.name else { return nil }
            return name.better.inserting(RepairFormula.prefix(title.value), at: name.offsets)
        }
        if let own = name.sheet {
            guard let position = RepairTexts.index(own), entries.indices.contains(position),
                let after = text(entries[position])
            else {
                return nil
            }
            return ([ContentEdit(part: main, site: .node(name.site), operation: .setText(after))], after)
        }
        guard let last = name.site.last, !taken.contains(nil) else { return nil }
        var edits = [ContentEdit(part: main, site: .node(name.site), operation: .remove)]
        var texts: [String] = []
        for (position, entry) in entries.enumerated() where entry.kind == .worksheet && entry.part != nil {
            guard !taken.contains(position) else { continue }
            guard let after = text(entry),
                let element = SmallElement(
                    XMLName(.spreadsheetML, "definedName"),
                    name.attributes + [.init(XMLName(nil, "localSheetId"), String(position))], text: after)
            else { return nil }
            texts.append(after)
            edits.append(
                ContentEdit(
                    part: main, site: .node(Array(name.site.dropLast())),
                    operation: .insert(element, before: last.index)))
        }
        return texts.isEmpty ? nil : (edits, texts.joined(separator: "\n"))
    }

    /// The names that a macro, a query, a chart, a control or a pivot table uses: none of them is on a sheet, so a
    /// name of a sheet is not found there.
    private func usedOutsideSheets(_ names: [BareName]) throws -> Set<Int> {
        let keys = names.map { ($0.number, SheetRenames.fold($0.name)) }
        let every = Set(names.map(\.number))
        var used: Set<Int> = []
        func look(_ text: String) {
            for (number, key) in keys where !used.contains(number) && RepairTexts.hasWord(text, key) {
                used.insert(number)
            }
        }
        let macros = macroParts
        let sheets = Set(context.sheets.entries.filter { $0.kind == .worksheet }.compactMap(\.part))
        let kinds = MentionParts(package, context)
        let shortest = keys.map(\.1.count).min() ?? 1
        for part in context.index.parts where part != context.format.mainPart && !sheets.contains(part) {
            try Task.checkCancellation()
            if macros.contains(part) {
                guard let project = try self.macros(part) else { return every }
                project.modules.forEach(look)
                guard project.hasForms else { continue }
                let fold = { (text: String) in String(decoding: SheetRenames.fold(text), as: UTF8.self) }
                let words = keys.map { String(decoding: $0.1, as: UTF8.self) }
                guard let inForms = project.mentionedInForms(words, fold: fold) else { throw CancellationError() }
                for (key, isFound) in zip(keys, inForms) where isFound { used.insert(key.0) }
                continue
            }
            // what is no text cannot be searched for a word as short as this
            guard let reading = try kinds.reading(of: part) else { continue }
            if case .binary = reading { return every }
            if MentionParts.isCustomXML(part) {
                switch MashupReader.read(part, in: package, limits: context.limits, budget: context.budget) {
                case .absent: break
                case .queries(let queries):
                    if queries.readsWholeNameList { return every }
                    look(queries.text)
                case .unreadable(let defect):
                    if defect == .cancelled { throw CancellationError() }
                    return every
                }
            }
            let isConnection = part.asciiLowercased == "/xl/connections.xml"
            let pass = PlaceWalk(minimum: shortest) { place, text, _ in
                switch place {
                case .formula, .location, .range: look(text)
                case .unknown: if isConnection { look(text) }
                case .plain, .sheet, .title, .pivotSource, .target: break
                }
            }
            if try !walk(part, pass) { return every }
        }
        return used
    }
}
