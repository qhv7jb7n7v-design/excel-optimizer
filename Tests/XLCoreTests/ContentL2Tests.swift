import Foundation
import Testing

@testable import XLCore
@testable import XLPackage

/// The list of fixes as a module would hand it over: from the right copy of the fixture, with the causes and losses that
/// `expected.json` gives. Nothing in it comes from our modules or the planner.
private struct FixList {
    var fixes: [ContentFix] = []

    init(_ fixture: RepairFixture, _ books: PairedBooks) async throws {
        var edits: [Line: [ContentEdit]] = [:]
        var clearing: Set<Line> = []
        var lines: [Line] = []
        for entry in try books.differences() where entry.content == .different {
            let part = try #require(entry.part)
            let expected = fixture.edits.filter { "/" + $0.part == part.rawValue }
            let pair = try await PairWalk.compare(part, in: books)
            var changes: [ObservedChange] = []
            try Alignment.forEachChange(pair, in: books) { changes += $0 }
            for change in changes where !Self.isConsequence(change, changes) {
                for (edit, isFormula, isClearing) in try Self.edits(change, part) {
                    let line = Line(try Self.kind(change, isFormula, expected), edit, change)
                    if edits[line] == nil { lines.append(line) }
                    edits[line, default: []].append(edit)
                    if isClearing { clearing.insert(line) }
                }
            }
        }
        // the formulas with a new name go with the first sheet
        let renamed = lines.first { $0.kind == .longSheetName && $0.place != "" }
        if let renamed, let others = edits.removeValue(forKey: Line(.longSheetName, "")) {
            edits[renamed, default: []] += others
        }
        var ordinals: [FixKind: Int] = [:]
        for line in lines {
            guard let own = edits[line] else { continue }
            let kind = line.kind
            ordinals[kind, default: 0] += 1
            let losses = fixture.edits.filter { Self.kind($0) == kind }.map(\.loss)
            fixes.append(
                ContentFix(
                    id: FixID(kind, ordinals[kind] ?? 1), place: .workbook, loss: losses.map(Self.loss).max() ?? .none,
                    recalculates: clearing.contains(line),
                    mentions: kind == .longSheetName ? try Self.mentions(fixture) : [], edits: own))
        }
        fixes.sort { $0.id < $1.id }
        // that a module writes the same lines, and that no other ones pass, is asked in `XLModulesTests`
        fixes = try await ContentL2.trueLines(fixes, in: books)
    }

    /// The edits that one line of the list speaks of.
    private struct Line: Hashable {
        let kind: FixKind
        let place: String

        init(_ kind: FixKind, _ place: String) { (self.kind, self.place) = (kind, place) }

        init(_ kind: FixKind, _ edit: ContentEdit, _ change: ObservedChange) {
            self.kind = kind
            func steps(_ path: some Sequence<NodeStep>) -> String { path.map { "\($0.index)" }.joined(separator: "/") }
            if case .cell(let address, _) = change.what {
                place = kind == .longSheetName ? "" : "\(edit.part) \(address)"
                return
            }
            guard case .node(let path) = edit.site else {
                place = "\(edit.site)"
                return
            }
            place =
                switch kind {
                case .longSheetName: path.last?.name == "sheet" ? steps(path) : ""
                case .nameWithoutSheet, .themeLost, .customPartLost, .propertiesLost, .cellFont, .shapeGroup: ""
                case .emptyFilterValue: steps(path.prefix { $0.name != "filter" })
                case .longText: steps(path.prefix(1))
                case .totalsRow: steps(path.prefix(2))
                case .pivotTypes, .mergeOverlap: steps(path)
                default: edit.part.rawValue + steps(path)
                }
        }
    }

    /// Where a fixture may still say the old name: a text in a formula and the code of a macro in two of them, the list
    /// of sheets in all that have one.
    private static func mentions(_ fixture: RepairFixture) throws -> [ContentMention] {
        let properties = ContentMention(
            kind: .documentProperties, part: PartName(zipEntryName: "docProps/app.xml"), count: 1)
        let own: [String: ContentMention] = [
            "pos_sheet_name_everywhere.xlsx": ContentMention(
                kind: .formulaText, part: PartName(zipEntryName: "xl/worksheets/sheet2.xml"), count: 1),
            "pos_sheet_name_macro.xlsm": ContentMention(
                kind: .macro, part: PartName(zipEntryName: "xl/vbaProject.bin"), count: 1),
        ]
        return [properties] + [own[fixture.name]].compactMap { $0 }
    }

    static func loss(_ name: String) -> ContentLoss {
        ["none": .none, "alreadyLost": .alreadyLost, "noticeable": .noticeable, "formula": .formula][name] ?? .data
    }

    static func kind(_ edit: RepairFixture.Edit) -> FixKind? {
        switch edit.cause {
        case "1": .missingRuleFormat
        case "2": .emptyName
        case "3": .numberFormat
        case "4": edit.loss == "none" ? .notNumberFormula : .notNumber
        case "5": .emptyAnchor
        case "6": .pivotTypes
        case "7": .emptyList
        case "8": .longSheetName
        case "9": .longFontName
        case "10": .fontSize
        case "11": .longHeader
        case "12": .longText
        case "13": .nameWithoutSheet
        case "14": .argumentCount
        case "15": edit.loss == "formula" ? .badAddress : .nameLostSheet
        case "16": .frozenPane
        case "17": .validationTable
        case "18": .emptyFilterValue
        case "19": .filterOrder
        case "20": .totalsRow
        case "21": .pivotError
        case "22": .mergeOverlap
        case "23", "25", "K3": .elementOrder
        case "24": .emptyRun
        case "26": .emptyRules
        case "27": .shapeGroup
        case "29": .validationLostSheet
        case "30": .nameSeparator
        case "32": edit.isTheme ? .themeLost : edit.isProperties ? .propertiesLost : .customPartLost
        case "33": .lostSheetLink
        case "35": .cellOrder
        case "37": .nameLostLink
        case "K1": edit.loss == "none" ? .missingStringFormula : .missingString
        case "K2": edit.isEmptyBefore ? .emptyHeading : .otherHeading
        case "K4": .cellFont
        default: nil
        }
    }

    private static func kind(
        _ change: ObservedChange, _ isFormula: Bool, _ expected: [RepairFixture.Edit]
    ) throws -> FixKind {
        var candidates = expected
        if case .cell(let address, _) = change.what {
            candidates = expected.filter { $0.at.hasSuffix("!\(address)") }
        }
        if candidates.isEmpty {
            // the type of a part that a relationship led to
            guard case .removed(let type) = change.what else { return .themeLost }
            return type.attribute("ContentType")?.contains("properties") == true ? .propertiesLost : .themeLost
        }
        let kinds = Set(candidates.compactMap(kind))
        if kinds.count == 2, kinds.contains(.argumentCount) {
            return isFormula ? .argumentCount : try #require(kinds.first { $0 != .argumentCount })
        }
        try #require(kinds.count == 1, "\(change.what): \(kinds)")
        return try #require(kinds.first)
    }

    /// What L2 works out by itself.
    private static func isConsequence(_ change: ObservedChange, _ all: [ObservedChange]) -> Bool {
        switch change.what {
        case .attribute(let name, _, _):
            name.local == "fullCalcOnLoad" || name.local == "space" || name.local == "count"
        case .inserted(let element, _): element.name == "calcPr"
        case .removed(let element):
            ["Type", "ContentType"].contains { element.attribute($0)?.contains("calcChain") == true }
        default: false
        }
    }

    static func edits(
        _ change: ObservedChange, _ part: PartName
    ) throws -> [(edit: ContentEdit, isFormula: Bool, isClearing: Bool)] {
        func node(_ operation: ContentOperation) -> [(edit: ContentEdit, isFormula: Bool, isClearing: Bool)] {
            [(ContentEdit(part: part, site: .node(change.path), operation: operation), false, false)]
        }
        switch change.what {
        case .attribute(let name, _, let new): return node(.setAttribute(xmlName(name), new))
        case .text(_, let new): return node(.setText(new))
        case .namespace(_, let new): return node(.setNamespace(new))
        case .removed: return node(.remove)
        case .inserted(let element, let gap): return node(.insert(try small(element), before: gap.upperBound))
        case .reordered(let order): return node(.reorder(order))
        case .row: return []
        case .declarations, .markup: throw CancellationError()
        case .cell(let address, let cell):
            func field(_ field: CellField, _ operation: ContentOperation) -> ContentEdit {
                ContentEdit(part: part, site: .cell(address, field), operation: operation)
            }
            let new = try #require(cell.new)
            if let inline = new.inline {
                guard let old = cell.old?.inline, let cellNode = cell.old?.element, old.children.count > 1 else {
                    return [(field(.content, .setInlineString(ContentRules.text(inline))), false, false)]
                }
                return try runs(old, inline, change.path + [NodeStep("c", try index(cellNode))], part)
                    .map { ($0, false, false) }
            }
            if new.formula == nil, new.value == nil, cell.old?.formula == nil {
                return [(field(.content, .remove), false, false)]
            }
            var edits: [(edit: ContentEdit, isFormula: Bool, isClearing: Bool)] = []
            let isCleared = new.value == nil && new.formula != nil
            if new.formula == nil, cell.old?.formula != nil {
                edits.append((field(.formula, .remove), true, false))
            } else if let formula = new.formula, formula.text != cell.old?.formula?.text {
                edits.append((field(.formula, .setText(formula.text)), true, isCleared))
            }
            if new.value != cell.old?.value {
                edits.append((field(.value, new.value.map(ContentOperation.setText) ?? .remove), false, isCleared))
            }
            if new.type != cell.old?.type {
                edits.append((field(.type, new.type.map(ContentOperation.setText) ?? .remove), false, isCleared))
            }
            return edits
        }
    }

    private static func index(_ cell: ObservedElement) throws -> Int {
        let row = try #require(cell.tree.tops.first)
        return try #require(cell.tree.children(row).firstIndex(of: cell.node))
    }

    /// Runs behind the cut are gone, the last one is shorter.
    private static func runs(
        _ old: ObservedElement, _ new: ObservedElement, _ path: [NodeStep], _ part: PartName
    ) throws -> [ContentEdit] {
        let (a, b) = (old.children, new.children)
        let inline = path + [NodeStep("is", 0)]
        return a.indices.compactMap { index in
            let run = inline + [NodeStep("r", index)]
            if index >= b.count { return ContentEdit(part: part, site: .node(run), operation: .remove) }
            let (x, y) = (a[index].children, b[index].children)
            guard let t = x.firstIndex(where: { $0.name == "t" }), x[t].text != y[t].text else { return nil }
            return ContentEdit(part: part, site: .node(run + [NodeStep("t", t)]), operation: .setText(y[t].text))
        }
    }

    static func xmlName(_ name: ObservedName) -> XMLName {
        XMLName(name.uri.isEmpty ? nil : XMLNamespace.resolve(name.uri).0, name.local)
    }

    private static func small(_ element: ObservedElement) throws -> SmallElement {
        try #require(
            SmallElement(
                xmlName(ObservedName(uri: element.uri, local: element.name)),
                element.attributes.map { .init(xmlName($0.name), $0.value) },
                text: element.children.isEmpty ? element.text : "", children: try element.children.map(small)))
    }
}

extension RepairFixture.Edit {
    fileprivate var isTheme: Bool { before.contains("theme") }
    fileprivate var isProperties: Bool { before.contains("docProps") }
    fileprivate var isEmptyBefore: Bool { before.isEmpty }
}

extension ContentFix {
    fileprivate func with(
        loss: ContentLoss? = nil, recalculates: Bool? = nil,
        mentions: [ContentMention]? = nil, edits: [ContentEdit]? = nil
    ) -> ContentFix {
        ContentFix(
            id: id, place: place, alsoAt: alsoAt, before: self.before, after: self.after, loss: loss ?? self.loss,
            recalculates: recalculates ?? self.recalculates, mentions: mentions ?? self.mentions,
            edits: edits ?? self.edits)
    }
}

@Suite struct ContentL2FixtureTests {
    /// Every right copy passes, and every fix loses what the card says, not less.
    @Test func rightCopies() async throws {
        let fixtures = try RepairFixture.all()
        #expect(fixtures.count > 60)
        for fixture in fixtures {
            let books = try fixture.books()
            let list = try await FixList(fixture, books)
            let report = try await ContentL2.check(list.fixes, in: books)
            #expect(report.passed, "\(fixture.name): \(report.failures) \(list.fixes.map(\.edits))")
            #expect(report.differences > 0)

            for (index, fix) in list.fixes.enumerated() where fix.loss != .none {
                var milder = list.fixes
                milder[index] = fix.with(loss: ContentLoss(rawValue: fix.loss.rawValue - 1))
                let report = try await ContentL2.check(milder, in: books)
                #expect(
                    report.failures.map(\.reason) == [.heavierLoss] && report.failures.first?.culprit == fix.id,
                    "\(fixture.name) \(fix.id): \(report.failures)")
            }
        }
    }

    /// The list says more or less than was done.
    @Test func otherLists() async throws {
        for fixture in try RepairFixture.all() {
            let books = try fixture.books()
            let list = try await FixList(fixture, books)
            for (index, fix) in list.fixes.enumerated() {
                var fewer = list.fixes
                fewer.remove(at: index)
                let missing = try await ContentL2.check(fewer, in: books)
                // the value goes with the new formula of the same cell anyway
                let isImplied = fixture.name == "pos_string_index_rounding.xlsx" && fix.kind == .missingStringFormula
                #expect(missing.passed == isImplied, "\(fixture.name) without \(fix.id)")
                for number in fix.edits.indices where fix.edits.count > 1 {
                    var edits = fix.edits
                    edits.remove(at: number)
                    var lists = list.fixes
                    lists[index] = fix.with(edits: edits)
                    let report = try await ContentL2.check(lists, in: books)
                    // `v` and `t` go with a formula that is counted anew
                    let isImplied = fix.recalculates && report.passed
                    #expect(!report.passed || isImplied, "\(fixture.name) without \(fix.edits[number])")
                }
            }
            // nothing was done
            let same = try PairFiles.books(fixture.source, fixture.source)
            let report = try await ContentL2.check(list.fixes, in: same)
            #expect(Set(report.failures.compactMap(\.culprit)) == Set(list.fixes.map(\.id)), "\(fixture.name)")
            #expect(
                report.failures.allSatisfy { [.notApplied, .recalculation, .forgottenMention].contains($0.reason) })
        }
    }

    /// Nobody was told that a text or a macro still says the old name of the sheet.
    @Test func untoldMentions() async throws {
        for fixture in try RepairFixture.all() where fixture.name.hasPrefix("pos_sheet_name") {
            let books = try fixture.books()
            let list = try await FixList(fixture, books).fixes
            for index in list.first(where: { $0.kind == .longSheetName })?.mentions.indices ?? 0..<0 {
                let fixes = list.map { fix in
                    var mentions = fix.mentions
                    if fix.kind == .longSheetName { mentions.remove(at: index) }
                    return fix.with(mentions: mentions)
                }
                let report = try await ContentL2.check(fixes, in: books)
                #expect(Set(report.failures.map(\.reason)) == [.forgottenMention], "\(fixture.name) \(index)")
            }
        }
    }

    @Test func extraChanges() async throws {
        let fixtures = Dictionary(uniqueKeysWithValues: try RepairFixture.all().map { ($0.name, $0) })
        let extras = try RepairFixture.extras()
        #expect(extras.count >= 42)
        for extra in extras {
            let fixture = try #require(fixtures[extra.book])
            let list = try await FixList(fixture, try fixture.books())
            let books = try fixture.books { parts in
                let index = try #require(parts.firstIndex { $0.name == extra.part })
                let (old, new) = (Array(extra.old.utf8), Array(extra.new.utf8))
                let range = extra.offset..<(extra.offset + old.count)
                try #require(parts[index].data[range].elementsEqual(old), "\(extra.kind)")
                parts[index].data.replaceSubrange(range, with: new)
            }
            let report = try await ContentL2.check(list.fixes, in: books)
            #expect(!report.passed, "\(extra.book) \(extra.kind): \(extra.why)")
            if ProcessInfo.processInfo.environment["XLOPT_SHOW"] != nil {
                print(
                    "EXTRA \(extra.kind): \(report.failures.map { "\($0.reason) \(String(describing: $0.culprit?.kind))" })"
                )
            }
        }
    }
}
