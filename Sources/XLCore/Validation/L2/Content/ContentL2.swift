import Foundation
import XLPackage

/// The check of a repaired copy against the list the person agreed to (design 7.1, sections 4 and 5; ADR-0015, item 4):
/// the source with the confirmed edits made in it is the copy, no more and no less, and none of them loses more than was
/// shown. It is worked out from the list and the two files alone, never from the plan of the write.
enum ContentL2 {
    /// Throws only when the task is cancelled. Whatever cannot be read or paired is a failure of the copy.
    static func check(_ fixes: [ContentFix], in books: PairedBooks) async throws(CancellationError) -> ContentL2Report {
        var check = ContentCheck(fixes, books)
        return try await check.run()
    }

    /// The same fixes with the places and the texts that are true of these two versions: for tests.
    static func trueLines(
        _ fixes: [ContentFix], in books: PairedBooks
    ) async throws(CancellationError) -> [ContentFix] {
        var check = ContentCheck(fixes, books, isKept: true)
        _ = try await check.run()
        return check.lines.expected
    }

    /// `source`: the workbook as the preflight opened it. `copy`: the file that L1 has read and that the commit renames.
    static func check(
        _ fixes: [ContentFix], source: ZipPackage, copy: ReadOnlyFile, limits: ReadLimits
    ) async throws(CancellationError) -> ContentL2Report {
        let books: PairedBooks
        do throws(ZipStructureError) {
            books = try PairedBooks(source: source, copy: copy, limits: limits)
        } catch {
            return ContentL2Report(checkedParts: 0, differences: 0, failures: [ContentL2Failure(reason: .unreadable)])
        }
        return try await check(fixes, in: books)
    }
}

private struct ContentCheck {
    /// An edit by its place in the list.
    struct Ref: Hashable {
        let fix, edit: Int32
    }

    /// The edits of one part, by the way they are found again.
    private struct PartEdits {
        var cells: [CellAddress: [Ref]] = [:]
        /// Inside of a cell: the row among the children of `sheetData`, the cell among those of the row.
        var inCells: [Int: [Int: [Ref]]] = [:]
        /// Another order of the cells of a row.
        var rows: [Int: [Ref]] = [:]
        var nodes: [Ref] = []
    }

    /// What no fix asks for by name, but what has to go with it.
    private struct Consequence {
        let edit: ContentEdit
        let reason: ContentL2Failure.Reason
    }

    private let fixes: [ContentFix]
    private let books: PairedBooks
    private let source: ContentBook
    private let rules: ContentRules
    let lines: ContentLines

    private var failures: [ContentL2Failure] = []
    private var known: Set<ContentL2Failure> = []
    private var differences = 0
    private var losses: [ContentLoss]
    /// Formulas that are gone, and those that lost their value.
    private var (lostFormulas, clearedValues) = (0, 0)
    private var isClearing: [Bool]
    /// As the copy has them.
    private var mergeCounts: [PartName: String] = [:]

    /// One file has no use for more.
    private static let mostFailures = 1_000
    private static let longestOutline = 64 << 20

    init(_ fixes: [ContentFix], _ books: PairedBooks, isKept: Bool = false) {
        self.fixes = fixes
        self.books = books
        source = ContentBook(books.source, limits: books.limits)
        lines = ContentLines(fixes, source, isKept: isKept)
        rules = ContentRules(source, lines, names: Self.names(fixes, source))
        losses = Array(repeating: .none, count: fixes.count)
        isClearing = Array(repeating: false, count: fixes.count)
    }

    /// The new names of sheets by the place of the sheet.
    private static func names(_ fixes: [ContentFix], _ source: ContentBook) -> [Int: String] {
        var names: [Int: String] = [:]
        for fix in fixes where fix.kind == .longSheetName {
            for edit in fix.edits where edit.part.asciiLowercased == source.workbook?.asciiLowercased {
                if case .node(let path) = edit.site, path.count == 2, path[0].name == "sheets", path[1].name == "sheet",
                    case .setAttribute(XMLName(nil, "name"), let name?) = edit.operation
                {
                    names[path[1].index] = name
                }
            }
        }
        return names
    }

    private mutating func fail(_ reason: ContentL2Failure.Reason, _ part: PartName?, _ fix: Int32? = nil) {
        let failure = ContentL2Failure(reason: reason, part: part, culprit: fix.map { fixes[Int($0)].id })
        guard failures.count < Self.mostFailures, known.insert(failure).inserted else { return }
        failures.append(failure)
    }

    private func edit(_ ref: Ref) -> ContentEdit { fixes[Int(ref.fix)].edits[Int(ref.edit)] }

    // MARK: the package

    mutating func run() async throws(CancellationError) -> ContentL2Report {
        var byPart: [String: [Ref]] = [:]
        for (index, fix) in fixes.enumerated() {
            if fix.edits.isEmpty { fail(.notApplied, nil, Int32(index)) }
            for (number, edit) in fix.edits.enumerated() {
                byPart[edit.part.asciiLowercased, default: []].append(Ref(fix: Int32(index), edit: Int32(number)))
            }
        }
        let entries: [EntryDifference]
        do throws(PairWalkError) {
            entries = try books.differences()
        } catch {
            try fail(error, nil)
            return report(books.source.index.entries.count)
        }

        var changed: [PartName] = []
        var gone: [PartName] = []
        for entry in entries {
            switch entry.content {
            case .different where entry.sourceName == entry.copyName && entry.part != nil:
                if let part = entry.part { changed.append(part) }
            case .onlyInSource where entry.part != nil:
                if let part = entry.part { gone.append(part) }
            default:
                differences += 1
                fail(.undeclared, entry.part)
            }
        }
        // what goes with a formula is known when all sheets are read
        let last = [source.workbook, source.workbook.map(ContentBook.relationships), .contentTypes].compactMap { $0 }
            .map(\.asciiLowercased)
        for part in changed where !last.contains(part.asciiLowercased) {
            try await compare(part, byPart.removeValue(forKey: part.asciiLowercased) ?? [], [])
        }
        differences += gone.count
        checkChain(gone)
        for name in last {
            guard
                let part = source.part(name)
                    ?? books.source.index.entries.compactMap(\.part).first(where: {
                        $0.asciiLowercased == name
                    })
            else { continue }
            let consequences = consequences(of: part)
            let refs = byPart.removeValue(forKey: name) ?? []
            if changed.contains(part) {
                try await compare(part, refs, consequences)
            } else {
                for consequence in consequences { fail(consequence.reason, part) }
                for ref in refs { fail(.notApplied, part, ref.fix) }
            }
        }
        for (_, refs) in byPart {
            for ref in refs { fail(.notApplied, edit(ref).part, ref.fix) }
        }

        checkLosses()
        checkUnfinished()
        try checkLines()
        let consequences = ContentConsequences(fixes, books, source, changed: changed)
        for failure in try await consequences.failures() where known.insert(failure).inserted {
            if self.failures.count < Self.mostFailures { self.failures.append(failure) }
        }
        let copied = books.copy.index.entries.count
        return report(max(copied, books.source.index.entries.count))
    }

    private func report(_ parts: Int) -> ContentL2Report {
        ContentL2Report(checkedParts: parts, differences: differences, failures: failures)
    }

    private mutating func fail(_ error: PairWalkError, _ part: PartName?) throws(CancellationError) {
        switch error.reason {
        case .cancelled: throw CancellationError()
        case .unreadable, .changedWhileRead: fail(.unreadable, part)
        case .tooLong, .tooManyChanges: fail(.tooDifferent, part)
        }
    }

    // MARK: what goes with a formula

    /// The chain of calculation leaves with the first formula that is gone, all of it, and never alone.
    private mutating func checkChain(_ gone: [PartName]) {
        let chains = lostFormulas > 0 ? source.calculationChains : []
        for part in gone where !chains.contains(part) { fail(.undeclared, part) }
        for part in chains where !gone.contains(part) { fail(.calculationChain, part) }
    }

    private func consequences(of part: PartName) -> [Consequence] {
        guard let root = source.root(part) else { return [] }
        func remove(_ index: Int, _ child: ObservedElement) -> Consequence {
            Consequence(
                edit: ContentEdit(part: part, site: .node([NodeStep(child.name, index)]), operation: .remove),
                reason: .calculationChain)
        }
        let children = Array(root.children.enumerated())
        if part.asciiLowercased == source.workbook?.asciiLowercased {
            return clearedValues > 0 && !source.asksForCalculation ? [askForCalculation(root, part)] : []
        }
        guard lostFormulas > 0 else { return [] }
        if part.asciiLowercased == PartName.contentTypes.asciiLowercased {
            return children.filter { _, child in
                child.name == "Override"
                    && source.part(child.attribute("PartName") ?? "/").map(source.calculationChains.contains) == true
            }.map(remove)
        }
        return children.filter { _, child in
            let link = source.relationship(child, of: source.workbook)
            return link.kind == "calcChain" || link.part.map(source.calculationChains.contains) == true
        }.map(remove)
    }

    private func askForCalculation(_ workbook: ObservedElement, _ part: PartName) -> Consequence {
        let name = XMLName(nil, "fullCalcOnLoad")
        if let index = workbook.children.firstIndex(where: { $0.isNamed(.spreadsheetML, "calcPr") }) {
            return Consequence(
                edit: ContentEdit(
                    part: part, site: .node([NodeStep("calcPr", index)]), operation: .setAttribute(name, "1")),
                reason: .recalculation)
        }
        // CT_Workbook, 18.2.27
        let later: Set = [
            "oleSize", "customWorkbookViews", "pivotCaches", "smartTagPr", "smartTagTypes", "webPublishing",
            "fileRecoveryPr", "webPublishObjects", "extLst",
        ]
        let index = workbook.children.firstIndex { later.contains($0.name) } ?? workbook.children.count
        let operation = SmallElement(XMLName(.spreadsheetML, "calcPr"), [.init(name, "1")]).map {
            ContentOperation.insert($0, before: index)
        }
        return Consequence(
            edit: ContentEdit(part: part, site: .node([]), operation: operation ?? .remove), reason: .recalculation)
    }

    // MARK: losses

    private mutating func judge(_ verdict: ContentRules.Verdict, _ fix: Int32, _ part: PartName?) {
        switch verdict {
        case .wrong: fail(.otherText, part, fix)
        case .hides: fail(.heavierLoss, part, fix)
        case .loses(let loss): losses[Int(fix)] = max(losses[Int(fix)], loss)
        }
    }

    private mutating func checkLosses() {
        for (index, fix) in fixes.enumerated() {
            let number = Int32(index)
            judge(rules.whole(fix, index), number, fix.edits.first?.part)
            if losses[index] > fix.loss { fail(.heavierLoss, fix.edits.first?.part, number) }
            if fix.recalculates, !isClearing[index] { fail(.recalculation, fix.edits.first?.part, number) }
        }
    }

    private mutating func checkUnfinished() {
        for index in rules.unfinished(mergeCounts: mergeCounts) {
            fail(.otherText, fixes[index].edits.first?.part, Int32(index))
        }
    }

    /// The person agreed to a place and to texts, so the line has to be true in all of them.
    private mutating func checkLines() throws(CancellationError) {
        do throws(SheetFormError) {
            let (wrong, elsewhere, unknown) = try lines.finish()
            let isKnown = failures.isEmpty
            for index in wrong { fail(.otherText, fixes[index].edits.first?.part, Int32(index)) }
            for index in elsewhere {
                // the place was found by relationships that are not in order: the file is to blame, not the list
                if let part = source.damagedLinks {
                    fail(.unreadable, part, Int32(index))
                } else {
                    fail(.otherText, fixes[index].edits.first?.part, Int32(index))
                }
            }
            // what was not found in the copy has been told already
            if isKnown { for index in unknown { fail(.notApplied, fixes[index].edits.first?.part, Int32(index)) } }
        } catch {
            if case .cancelled = error { throw CancellationError() }
            fail(.unreadable, source.related("sharedStrings"))
        }
    }

    // MARK: one part

    private func sorted(_ refs: [Ref]) -> PartEdits {
        var edits = PartEdits()
        for ref in refs {
            switch edit(ref).site {
            case .cell(let address, _): edits.cells[address, default: []].append(ref)
            case .node(let path):
                if path.count >= 2, path[0].name == "sheetData", path[1].name == "row" {
                    if path.count == 2 {
                        edits.rows[path[1].index, default: []].append(ref)
                    } else {
                        edits.inCells[path[1].index, default: [:]][path[2].index, default: []].append(ref)
                    }
                } else {
                    edits.nodes.append(ref)
                }
            }
        }
        return edits
    }

    private mutating func compare(
        _ part: PartName, _ refs: [Ref], _ consequences: [Consequence]
    ) async throws(CancellationError) {
        var edits = sorted(refs)
        var nodes: [ObservedChange] = []
        var (newRows, filledRows): (Set<Int>, Set<Int>) = ([], [])
        let pair: PartPair
        do throws(PairWalkError) {
            pair = try await PairWalk.compare(part, in: books, hint: hint(edits.nodes))
            try Alignment.forEachChange(pair, in: books) { changes throws(PairWalkError) in
                differences += changes.count
                for change in changes {
                    switch change.what {
                    case .declarations, .markup: fail(.undeclared, part)
                    case .cell(let address, let cell):
                        if compareCell(part, address, cell, change.path, &edits), cell.old == nil {
                            filledRows.insert(address.row)
                        }
                    case .row(let number, let isPlain):
                        if isPlain { newRows.insert(number) } else { fail(.undeclared, part) }
                    case .reordered(let order) where Self.isRow(change.path):
                        compareRow(pair, change.path[1].index, order, &edits)
                    default:
                        if change.path.first?.name == "sheetData" {
                            fail(.undeclared, part)
                        } else {
                            nodes.append(change)
                        }
                    }
                }
                guard nodes.count <= ContentEdit.maximumCount else {
                    throw PairWalkError(reason: .tooManyChanges, side: nil)
                }
            }
            if !newRows.isSubset(of: filledRows) { fail(.undeclared, part) }
            let left = Array(edits.cells.values) + Array(edits.rows.values) + edits.inCells.values.flatMap(\.values)
            for ref in left.joined() { fail(.notApplied, part, ref.fix) }
            if !nodes.isEmpty || !edits.nodes.isEmpty || !consequences.isEmpty {
                try compareNodes(pair, edits.nodes, consequences, nodes)
            }
        } catch {
            try fail(error, part)
        }
    }

    /// Which children the list takes away or puts in, for a part where too many differ to find that out.
    private func hint(_ refs: [Ref]) -> MatchHint {
        var hint = MatchHint()
        for ref in refs {
            guard case .node(let path) = edit(ref).site, path.count <= 2 else { continue }
            switch edit(ref).operation {
            case .remove:
                guard let last = path.last else { continue }
                hint.lists[path.count == 1 ? nil : path[0].index, default: MatchHint.List()].gone.insert(last.index)
            case .insert(_, let index) where path.count < 2:
                hint.lists[path.first?.index, default: MatchHint.List()].new[index, default: 0] += 1
            default: break
            }
        }
        return hint
    }

    private static func isRow(_ path: [NodeStep]) -> Bool {
        path.count == 2 && path[0].name == "sheetData" && path[1].name == "row"
    }

    private mutating func compareRow(_ pair: PartPair, _ row: Int, _ order: [Int], _ edits: inout PartEdits) {
        let part = pair.part
        guard let refs = edits.rows.removeValue(forKey: row), refs.count == 1,
            case .reorder(let wanted) = edit(refs[0]).operation
        else {
            fail(.undeclared, part)
            return
        }
        guard wanted == order else {
            fail(.otherText, part, refs[0].fix)
            return
        }
        // `Alignment` told the cells by their addresses, and none of them has changed for this
        let fix = fixes[Int(refs[0].fix)]
        // `sheetData` has no children but rows
        let first = pair.source.stretches.firstIndex { $0.kind == .row } ?? 0
        lines.row(Int(refs[0].fix), pair.source.stretches[first + row].detail, of: part)
        judge(fix.kind == .cellOrder ? .loses(.none) : ContentRules.unproven(fix, .data), refs[0].fix, part)
    }

    // MARK: cells

    /// False: nobody asked for it.
    private mutating func compareCell(
        _ part: PartName, _ address: CellAddress, _ change: CellChange, _ row: [NodeStep], _ edits: inout PartEdits
    ) -> Bool {
        var refs = edits.cells.removeValue(forKey: address) ?? []
        if let old = change.old?.element, row.count == 2, edits.inCells[row[1].index] != nil,
            let index = Self.index(of: old)
        {
            refs += edits.inCells[row[1].index]?.removeValue(forKey: index) ?? []
        }
        let all = refs
        refs = withoutRepeats(refs)
        if let old = change.old, let new = change.new {
            if old.formula != nil, new.formula == nil { lostFormulas += 1 }
            // an error without its word is no value either, and Excel has to find one
            if old.formula != nil, new.formula != nil, new.value == nil,
                old.value != nil || refs.contains(where: { fixes[Int($0.fix)].recalculates })
            {
                clearedValues += 1
                for ref in refs { isClearing[Int(ref.fix)] = true }
                if !refs.contains(where: { fixes[Int($0.fix)].recalculates }) {
                    fail(.recalculation, part, refs.first?.fix)
                }
                // every line that takes the value away says so, whatever the others of the cell do
                for ref in all where !fixes[Int(ref.fix)].recalculates && clears(ref) {
                    fail(.recalculation, part, ref.fix)
                }
            }
        } else if change.old?.formula != nil {
            lostFormulas += 1
        }
        guard let first = refs.first else {
            fail(.undeclared, part)
            return false
        }
        guard let new = change.new, !change.isMore else {
            fail(.undeclared, part, first.fix)
            return true
        }

        let inside = refs.enumerated().map { index, ref -> (edit: ElementShape.CellEdit, id: Int) in
            let edit = edit(ref)
            switch edit.site {
            case .cell(_, let field): return (.field(field, edit.operation), index)
            case .node(let path): return (.inside(path.dropFirst(3), edit.operation), index)
            }
        }
        let clears = refs.contains { ref in
            guard fixes[Int(ref.fix)].recalculates, case .cell(_, let field) = edit(ref).site,
                // without a value there is nothing to take away, and the type stays with the cell
                change.old?.value != nil
            else { return false }
            return field == .formula || field == .value
        }
        do throws(ElementShape.Misfit) {
            let shape = try ElementShape.expectedCell(change.old?.element, address, inside, clearsValue: clears)
            guard shape.isSame(as: new.element) else {
                fail(.otherText, part, first.fix)
                return true
            }
        } catch {
            fail(.notApplied, part, refs[error.id].fix)
            return true
        }
        for (fix, own) in Dictionary(grouping: all, by: \.fix) {
            let isTold = own.contains { if case .cell = edit($0).site { true } else { false } }
            lines.cell(Int(fix), address, of: part, change.old, new, isTold: isTold)
        }
        if let old = change.old, !rules.isReasonTold(old, new, all.map { fixes[Int($0.fix)].kind }) {
            fail(.otherText, part, first.fix)
        }
        var children: [Int: [ObservedElement]] = [:]
        for (fix, own) in Dictionary(grouping: refs, by: \.fix) {
            let asked = own.map(edit)
            let fields = asked.filter { if case .cell = $0.site { true } else { false } }
            if !fields.isEmpty {
                judge(rules.cell(fixes[Int(fix)], fields, at: address, of: part, change.old, new), fix, part)
            }
            for one in asked {
                guard case .node(let path) = one.site, let cell = change.old?.element else { continue }
                judge(one, Array(path.dropFirst(3)), in: cell, fix, part, isInCell: true, &children)
            }
        }
        return true
    }

    /// Another formula, or no value: a new name of a sheet alone calculates the same.
    private func clears(_ ref: Ref) -> Bool {
        guard case .cell(_, let field) = edit(ref).site, fixes[Int(ref.fix)].kind != .longSheetName else {
            return false
        }
        return field == .formula || field == .value && edit(ref).operation == .remove
    }

    /// Two fixes of one cell may both ask for its value to go; that is one change.
    private func withoutRepeats(_ refs: [Ref]) -> [Ref] {
        guard refs.count > 1 else { return refs }
        var kept: [Ref] = []
        for ref in refs {
            let own = edit(ref)
            if own.operation == .remove, kept.contains(where: { $0.fix != ref.fix && edit($0) == own }) { continue }
            kept.append(ref)
        }
        return kept
    }

    private static func index(of cell: ObservedElement) -> Int? {
        let tree = cell.tree
        guard let row = tree.nodes.indices.last(where: { $0 < cell.node && tree.nodes[$0].next > cell.node }) else {
            return nil
        }
        return tree.children(row).firstIndex(of: cell.node)
    }

    // MARK: everything else

    private mutating func judge(
        _ edit: ContentEdit, _ path: [NodeStep], in root: ObservedElement, _ fix: Int32, _ part: PartName,
        isInCell: Bool, _ known: inout [Int: [ObservedElement]]
    ) {
        var chain = [root]
        for step in path {
            let parent = chain[chain.count - 1]
            let children = known[parent.node] ?? parent.children
            known[parent.node] = children
            guard children.indices.contains(step.index) else { return }
            chain.append(children[step.index])
        }
        let site = ContentRules.Site(edit: edit, chain: chain)
        if !isInCell { lines.node(Int(fix), site) }
        judge(rules.node(fixes[Int(fix)], Int(fix), site), fix, part)
    }

    private mutating func compareNodes(
        _ pair: PartPair, _ refs: [Ref], _ consequences: [Consequence], _ observed: [ObservedChange]
    ) throws(PairWalkError) {
        let part = pair.part
        let old = try outline(pair, .source)
        let new = try outline(pair, .copy)
        var edits = refs.enumerated().map { index, ref in shapeEdit(edit(ref), index) }
        let asked = consequences.filter { consequence in
            // a module may say it itself
            !refs.contains { edit($0) == consequence.edit }
        }
        edits += asked.enumerated().map { shapeEdit($1.edit, refs.count + $0) }
        do throws(ElementShape.Misfit) {
            guard let shape = try ElementShape.expected(old, edits), shape.isSame(as: new) else {
                explain(part, refs, asked, observed)
                return
            }
        } catch {
            if refs.indices.contains(error.id) {
                fail(.notApplied, part, refs[error.id].fix)
            } else {
                fail(.undeclared, part)
            }
            return
        }
        let merges = new.children.first { $0.isNamed(.spreadsheetML, "mergeCells") }
        mergeCounts[part] = merges?.attribute("count")
        // a list may have as many children as there are fixes: each is read once
        var children: [Int: [ObservedElement]] = [:]
        for ref in refs {
            guard case .node(let path) = edit(ref).site else { continue }
            judge(edit(ref), path, in: old, ref.fix, part, isInCell: false, &children)
        }
    }

    private func shapeEdit(_ edit: ContentEdit, _ id: Int) -> ElementShape.Edit {
        guard case .node(let path) = edit.site else { return ElementShape.Edit(path: [], operation: .remove, id: id) }
        return ElementShape.Edit(path: path[...], operation: edit.operation, id: id)
    }

    /// All of the part but the rows, which are told by their cells. Of a long list of strings those that are the same
    /// keep their place only.
    private func outline(_ pair: PartPair, _ side: PairSide) throws(PairWalkError) -> ObservedElement {
        let stretches = side == .source ? pair.source : pair.copy
        var changed = IndexSet()
        for change in pair.changes { changed.insert(integersIn: side == .source ? change.source : change.copy) }
        let reader = try StretchReader(pair.part, side, stretches, books)
        var bytes: [UInt8] = []
        for (index, stretch) in stretches.stretches.enumerated() {
            switch stretch.kind {
            case .prolog, .epilogue, .row: continue
            case .section, .sectionStart, .item, .root, .sectionEnd, .rootEnd: break
            }
            let name = stretches.names[stretch.detail]
            if stretch.kind == .section, ElementTree.split(name[...]).local == "si", !changed.contains(index) {
                bytes += [UInt8(ascii: "<")] + name + "/>".utf8
            } else {
                for content in try reader.take(index..<(index + 1)) { bytes += content.bytes }
            }
            guard bytes.count <= Self.longestOutline else { throw PairWalkError(reason: .tooLong, side: side) }
        }
        guard let tree = ElementTree(bytes, around: []), let top = tree.tops.first, tree.tops.count == 1 else {
            throw PairWalkError(reason: .unreadable(nil), side: side)
        }
        return ObservedElement(tree: tree, node: top)
    }

    /// The copy is wrong; says which fix is to blame, as far as the first account of the difference can tell.
    private mutating func explain(
        _ part: PartName, _ refs: [Ref], _ consequences: [Consequence], _ observed: [ObservedChange]
    ) {
        let count = failures.count
        var left = refs
        var missing = consequences
        for change in observed {
            if let index = missing.firstIndex(where: { Self.isPlace(change, of: $0.edit) }) {
                missing.remove(at: index)
                continue
            }
            if let index = left.firstIndex(where: { Self.isPlace(change, of: edit($0)) }) {
                if !Self.isDone(change, edit(left[index])) { fail(.otherText, part, left[index].fix) }
                left.remove(at: index)
                continue
            }
            switch change.what {
            case .attribute(let name, _, _) where name.local == "fullCalcOnLoad": fail(.recalculation, part)
            case .inserted(let element, _) where element.name == "calcPr": fail(.recalculation, part)
            default: fail(.undeclared, part)
            }
        }
        for ref in left { fail(.notApplied, part, ref.fix) }
        for consequence in missing { fail(consequence.reason, part) }
        if failures.count == count { fail(.undeclared, part) }
    }

    private static func isPlace(_ change: ObservedChange, of edit: ContentEdit) -> Bool {
        guard case .node(let path) = edit.site, change.path == path else { return false }
        switch (change.what, edit.operation) {
        case (.attribute(let name, _, _), .setAttribute(let other, _)): return name.isName(other)
        case (.text, .setText), (.removed, .remove), (.reordered, .reorder), (.namespace, .setNamespace): return true
        case (.inserted(let element, _), .insert(let small, _)): return element.name == small.name.localName
        default: return false
        }
    }

    private static func isDone(_ change: ObservedChange, _ edit: ContentEdit) -> Bool {
        switch (change.what, edit.operation) {
        case (.attribute(_, _, let new), .setAttribute(_, let wanted)): isSameText(new, wanted)
        case (.text(_, let new), .setText(let wanted)): isSameText(new, wanted)
        case (.namespace(_, let new), .setNamespace(let wanted)): isSameText(new, wanted)
        case (.reordered(let order), .reorder(let wanted)): order == wanted
        case (.inserted(let element, _), .insert(let small, _)): ElementShape(small).isSame(as: element)
        default: true
        }
    }
}
