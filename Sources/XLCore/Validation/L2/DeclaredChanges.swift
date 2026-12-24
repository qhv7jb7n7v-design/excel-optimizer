import XLPackage

package enum L2Error: Error, Sendable, Equatable {
    case cancelled
}

/// One version of a sheet; opened anew for every pass.
struct L2SheetSource: Sendable {
    let open: @Sendable () throws(PartReadError) -> any ByteSource

    init(_ open: @escaping @Sendable () throws(PartReadError) -> any ByteSource) {
        self.open = open
    }

    init(_ part: PartName, in package: any ReadOnlyPackage) {
        open = { () throws(PartReadError) -> any ByteSource in try package.stream(part) }
    }
}

/// The two comparisons of design 3.2, sections 5.2 and 5.3: the normal forms of the source and the copy, and the
/// copy against the source without exactly what the plan declares.
///
/// The declared part takes the plan's rule for an empty cell and applies it to the source with code of its own.
/// What the rule rests on is not taken from the plan: the boundary, the merges, links, notes, tables, pivot tables
/// and data validation are collected here, and whether two styles look the same is for the normal form to say.
/// Only `formatReference` areas are believed (design 3.2, section 5.3).
enum DeclaredChanges {
    /// Rows are named one by one in this many blocks of rows; a difference in a later block names its first row.
    static let detailedBlocks = 16

    /// - Parameters:
    ///   - related: `L2Areas.related` of the source.
    ///   - edit: nil compares the forms alone (`xlopt validate`).
    ///   - targets: the links of both books; nil: the numbers of the copy mean what they meant.
    ///
    /// Conditional formatting is compared by its rules if the edit changes it or there is no edit, else by its bytes.
    static func check(
        _ part: PartName, source: L2SheetSource, copy: L2SheetSource, sourceStyles: L2Styles, copyStyles: L2Styles,
        related: L2Related, edit: SheetEdit?, targets: LinkTargets? = nil, limits: ReadLimits
    ) async throws(L2Error) -> [L2Difference] {
        let collectsFormatting = edit.map { !$0.formats.isEmpty } ?? true
        var sourceOptions = SheetFormReader.Options()
        sourceOptions.collectsFormatting = collectsFormatting
        sourceOptions.readsDeclared = edit != nil
        if let edit {
            guard let declared = DeclaredEdit(edit, related: related.areas) else {
                // the plan asks for something this check does not know: it cannot be proven
                return [L2Difference(part: part, check: .undeclaredChange)]
            }
            sourceOptions.edit = declared
            sourceOptions.excludesDimension = declared.removesCells
            sourceOptions.excludesFormatting = declared.editsFormatting
        }
        sourceOptions.merged = edit?.basis?.merged ?? []
        var copyOptions = sourceOptions
        copyOptions.edit = nil
        copyOptions.targets = targets

        var first = await read(source, sourceStyles, sourceOptions, copy, copyStyles, copyOptions, limits: limits)
        var old: SheetForm
        var new: SheetForm
        switch try forms(first, part: part) {
        case .success(let pair): (old, new) = pair
        case .failure(let failure): return failure.differences
        }
        // The height of a row depends on the merges, and those of the plan are not believed. Where no cell goes and no
        // row loses its style, the declared bytes say that the rows are the same.
        if sourceOptions.edit.map({ $0.removesCells || $0.stripsLines }) ?? true {
            guard let merges = old.merges?.filter({ $0.firstRow < $0.lastRow }) else {
                return [L2Difference(part: part, check: .unreadable)]
            }
            if Set(merges) != Set(sourceOptions.merged) {
                sourceOptions.merged = merges
                copyOptions.merged = merges
                first = await read(source, sourceStyles, sourceOptions, copy, copyStyles, copyOptions, limits: limits)
                switch try forms(first, part: part) {
                case .success(let pair): (old, new) = pair
                case .failure(let failure): return failure.differences
                }
            }
        }

        if let declared = sourceOptions.edit {
            guard let missed = missedAreas(old, declared: declared) else {
                return [L2Difference(part: part, check: .unreadable)]
            }
            if !missed.isEmpty {
                // areas the plan does not name: read again with them, and see whether anything was cut there
                var corrected = declared
                corrected.keep += missed.cells
                corrected.keepLines += missed.cells + missed.lines
                sourceOptions.edit = corrected
                switch await read(source, sourceStyles, sourceOptions, limits: limits) {
                case .success(let form): old = form
                case .failure(.cancelled): throw .cancelled
                case .failure(.unreadable(let row)):
                    return [L2Difference(part: part, check: .unreadable, row: row)]
                }
            }
        }

        var found = old.differences(in: new, part: part, comparesFormatting: !collectsFormatting)
        if let edit { found += declaredDifferences(old, new, edit: edit, part: part) }

        // name the rows
        let groups = old.differingGroups(in: new)
        if !groups.isEmpty {
            let blocks = Set(groups.prefix(detailedBlocks))
            sourceOptions.detailedBlocks = blocks
            copyOptions.detailedBlocks = blocks
            let second = await read(source, sourceStyles, sourceOptions, copy, copyStyles, copyOptions, limits: limits)
            if case .success(let (oldRows, newRows)) = try forms(second, part: part) {
                let firstRows = Set(blocks.map { $0 * SheetForm.blockRows + 1 })
                found.removeAll { $0.row.map(firstRows.contains) ?? false }
                found += oldRows.differences(in: newRows, part: part, groupIsRow: true, comparesFormatting: false)
                    .filter { $0.row != nil }
                found += oldRows.undeclaredGroups(in: newRows).map {
                    L2Difference(part: part, check: .undeclaredChange, row: $0)
                }
            }
        }
        if collectsFormatting {
            guard let before = old.formatting, let after = new.formatting else {
                return [L2Difference(part: part, check: .unreadable)]
            }
            // rules in an unexpected place would be left out of the order; such a sheet is not edited (RANGE-003 §2.6)
            if edit != nil, old.hasNestedFormatting { found.append(L2Difference(part: part, check: .formatRules)) }
            if before != after || sourceStyles != copyStyles {
                found += try FormatRules.differences(
                    source: before, copy: after, sourceStyles: sourceStyles, copyStyles: copyStyles,
                    pivotPriorities: related.pivotPriorities, edits: edit?.formats, part: part, limits: limits)
            }
        }
        return Set(found).sorted()
    }

    // MARK: reading

    private struct Failure: Error {
        let differences: [L2Difference]
    }

    private typealias Reading = Result<SheetForm, SheetFormError>

    /// Both versions at once.
    private static func read(
        _ source: L2SheetSource, _ sourceStyles: L2Styles, _ sourceOptions: SheetFormReader.Options,
        _ copy: L2SheetSource, _ copyStyles: L2Styles, _ copyOptions: SheetFormReader.Options, limits: ReadLimits
    ) async -> (source: Reading, copy: Reading) {
        async let old = read(source, sourceStyles, sourceOptions, limits: limits)
        async let new = read(copy, copyStyles, copyOptions, limits: limits)
        return await (old, new)
    }

    private static func read(
        _ sheet: L2SheetSource, _ styles: L2Styles, _ options: SheetFormReader.Options, limits: ReadLimits
    ) async -> Reading {
        let stream: any ByteSource
        do throws(PartReadError) {
            stream = try sheet.open()
        } catch {
            return .failure(.unreadable(row: nil))
        }
        do throws(SheetFormError) {
            return .success(try SheetFormReader.read(stream, styles: styles, options: options, limits: limits))
        } catch {
            return .failure(error)
        }
    }

    private static func forms(
        _ readings: (source: Reading, copy: Reading), part: PartName
    ) throws(L2Error) -> Result<(SheetForm, SheetForm), Failure> {
        switch readings {
        case (.failure(.cancelled), _), (_, .failure(.cancelled)): throw .cancelled
        case (.failure(.unreadable(let row)), _), (_, .failure(.unreadable(let row))):
            return .failure(Failure(differences: [L2Difference(part: part, check: .unreadable, row: row)]))
        case (.success(let old), .success(let new)): return .success((old, new))
        }
    }

    // MARK: areas

    private struct Missed {
        var cells: [CellArea] = []
        var lines: [CellArea] = []
        var isEmpty: Bool { cells.isEmpty && lines.isEmpty }
    }

    /// Areas of the sheet itself that reach past the data and that the edit does not name. nil: some cannot be read.
    private static func missedAreas(_ form: SheetForm, declared: DeclaredEdit) -> Missed? {
        guard declared.removesCells || declared.stripsLines else { return Missed() }
        var missed = Missed()
        func reaches(_ area: CellArea) -> Bool {
            area.lastRow > declared.boundary.maxRow || area.lastColumn > declared.boundary.maxColumn
        }
        guard let areas = form.areas else { return nil }
        let known = Set(declared.keep)
        missed.cells = areas.filter { reaches($0) && !known.contains($0) }
        if declared.stripsLines {
            guard let input = form.inputAreas else { return nil }
            let knownLines = Set(declared.keepLines)
            missed.lines = input.filter { reaches($0) && !knownLines.contains($0) }
        }
        return missed
    }

    // MARK: what is declared and nothing else

    private static func declaredDifferences(
        _ old: SheetForm, _ new: SheetForm, edit: SheetEdit, part: PartName
    ) -> [L2Difference] {
        var found: [L2Difference] = []
        func add(_ check: L2Check, _ row: Int? = nil) {
            found.append(L2Difference(part: part, check: check, row: row))
        }
        if old.declaredOutside != new.declaredOutside { add(.undeclaredChange) }
        for block in old.undeclaredGroups(in: new) { add(.undeclaredChange, block * SheetForm.blockRows + 1) }

        if let basis = edit.basis, basis.boundary != old.boundary { add(.boundary) }
        // the rectangle of what is left if cells went, the old text if none did
        if old.tally.cells > 0 {
            if new.dimension != nil, !new.dimensionMatchesCells { add(.dimension) }
        } else if old.dimension != new.dimension {
            add(.dimension)
        }

        if !countsAgree(old, edit: edit) { add(.counts) }
        if !blocksAgree(old.formatBlocks, new.formatBlocks, edits: edit.formats) { add(.formatRules) }
        return found
    }

    private static func countsAgree(_ old: SheetForm, edit: SheetEdit) -> Bool {
        let tally = old.tally
        if let expected = edit.cells?.expected {
            guard tally.cells == expected.cells, tally.rowsOfCells == expected.rows else { return false }
        }
        if let expected = edit.lines?.expected {
            guard tally.styledRows == expected.rows, tally.columns == expected.columns,
                tally.removedColumns == expected.removedColumns, tally.rowsOfStyles == expected.removedRowsAlone,
                edit.cells == nil || tally.rowsOfBoth == expected.removedRowsWithCells
            else { return false }
        }
        // as in `XMLSplice`: an element matches once per edit that names its id
        for element in edit.elements {
            guard case .pageSetup(let ids) = element.selector else { return false }
            let matches = old.pageSetupIDs.filter { id in ids.contains { $0.utf8.elementsEqual(id.utf8) } }.count
            guard matches == element.expectedMatches else { return false }
        }
        return true
    }

    /// The blocks the edit does not name are the same bytes; a named one became its groups, in their order, each
    /// with the ranges of the plan or with those of its own block left as they were. The rules themselves are
    /// compared by `FormatRules`.
    private static func blocksAgree(
        _ old: [SheetForm.FormatBlock], _ new: [SheetForm.FormatBlock], edits: [FormatBlockEdit]
    ) -> Bool {
        var next = 0
        var rest = edits[...]
        for (index, block) in old.enumerated() {
            if let edit = rest.first, edit.block == index {
                rest = rest.dropFirst()
                guard edit.rules == block.rules else { return false }
                for group in edit.groups {
                    guard next < new.count, new[next].rules == group.rules.count,
                        rangesAgree(new[next].sqref, planned: Array(group.sqref.utf8), source: block.sqref)
                    else { return false }
                    next += 1
                }
            } else {
                guard next < new.count, new[next] == block else { return false }
                next += 1
            }
        }
        // an edit left over names no block, or one block twice
        return next == new.count && rest.isEmpty
    }

    /// The text of the plan; or the bytes of the source (`A:A`), when the plan names the same areas in the same
    /// order in another way (`A1:A1048576`). A third way of writing them is nobody's, and is refused.
    private static func rangesAgree(_ copy: [UInt8], planned: [UInt8], source: [UInt8]) -> Bool {
        if copy == planned { return true }
        guard copy == source, let areas = L2Reference.areas(source), !areas.isEmpty else { return false }
        return areas == L2Reference.areas(planned)
    }
}

extension SheetForm {
    /// Groups whose bytes are not the source's without the declared cuts.
    fileprivate func undeclaredGroups(in copy: SheetForm) -> [Int] {
        differingGroups(in: copy).filter { groups[$0]?.declared != copy.groups[$0]?.declared }
    }
}

extension DeclaredEdit {
    /// nil: the edit holds something this check has no reading of.
    init?(_ edit: SheetEdit, related: [CellArea]) {
        for element in edit.elements {
            guard case .pageSetup(let ids) = element.selector,
                element.removal == .attribute(XMLName(.officeRelationships, "id"))
            else { return nil }
            pageSetupIDs += ids
        }
        editsFormatting = !edit.formats.isEmpty
        guard edit.cells != nil || edit.lines != nil else { return }
        guard let basis = edit.basis else { return nil }
        removesCells = edit.cells != nil
        clearsSheetWithoutData = edit.cells?.clearsSheetWithoutData ?? false
        stripsLines = edit.lines != nil
        boundary = basis.boundary
        styleClasses = basis.styleClasses
        fonts = basis.fonts
        keep = basis.keep.map(\.area) + related
        keepLines = keep + (edit.lines?.input ?? [])
    }
}
