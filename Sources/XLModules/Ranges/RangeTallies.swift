// Pass 2 of the range operations (design 3.2, section 3.1): what RANGE-001 and RANGE-002 would take from every sheet
// with something past its data. One reading of a sheet serves both, alone and together.

import XLCore
import XLPackage

/// The answer for one opened workbook, worked out once. `RangeTrimOptimizer` and RANGE-002 build their plans from it.
struct RangeTallies: Sendable {
    /// One sheet that was read to the end and may be edited.
    struct Sheet: Sendable {
        let part: PartName
        let name: TextArgument
        /// Both operations must put this very value into their plans (ADR-0012, item 1).
        let basis: SheetBasis
        /// `LineStyleTrim.input`; nil: RANGE-002 is not possible here, because the sheet has no data or some data
        /// validation has a range nobody can read. The RANGE-002 figures of `tally` are zeros then.
        let input: [CellArea]?
        let tally: SheetTally
        var hasData: Bool { basis.boundary.maxRow > 0 }
    }

    /// A sheet with something past its data that must stay as it is, for a reason A-05 does not report.
    struct Skipped: Sendable, Equatable {
        enum Reason: Sendable, Equatable {
            /// `SheetCutter`, or the check of the copy (L2), would refuse it; also for the number of its patches.
            case unexpectedMarkup
            case unreadable(PartReadError)
        }

        let part: PartName
        let name: TextArgument
        let reason: Reason
    }

    var visible = VisibleStyles.byDefault
    /// In the order of the workbook.
    var sheets: [Sheet] = []
    var skipped: [Skipped] = []
    /// Neither operation may touch the workbook; A-05 has the finding. `sheets` and `skipped` are empty.
    var isBlocked = false
    /// L2 could not check any sheet, so nothing is offered though there is something to take. `isBlocked` then.
    var unreadableStyles: FormatBlockCheck.UnreadableStyles?
    /// Blocked because the workbook holds more of this than the limits allow.
    var limit: MemoFigure?

    static let memoKey = MemoKey<RangeTallies>("RANGE.tallies")

    /// Reads whatever is missing: passes 0 and 1, the formulas that read formats, then every sheet with a tail.
    /// Only for XML workbooks. Throws nothing but `CancellationError`.
    ///
    /// The value counts for nothing in the limits of the memo: its lists are the ones pass 0 and pass 1 have paid for.
    ///
    /// `patchLimit` is for tests; the first call for a workbook decides.
    static func load(
        from package: any ReadOnlyPackage, context: AnalysisContext, patchLimit: Int = SplicePatchList.defaultLimit
    ) async throws -> RangeTallies {
        let found = try await context.memo.value(for: memoKey) {
            try await read(from: package, context: context, patchLimit: patchLimit)
        }
        // a later read may have met the limit
        guard await context.memo.isLimitExceeded else { return found }
        return RangeTallies(isBlocked: true, limit: await context.memo.exceededFigure)
    }

    /// A sheet pass 1 found something on.
    private struct Candidate: Sendable {
        let part: PartName
        let name: TextArgument
        let scan: SheetScan
        let related: KeepAreas
    }

    private static func read(
        from package: any ReadOnlyPackage, context: AnalysisContext, patchLimit: Int
    ) async throws -> RangeTallies {
        let visible: VisibleStyles
        do {
            visible = try await RangeStyles.load(from: package, context: context).visible
        } catch is PartReadError {
            return RangeTallies(isBlocked: true)
        } catch is AnalysisMemoError {
            return RangeTallies(isBlocked: true)
        }
        var seen: Set<PartName> = []
        let entries = context.sheets.entries.filter { entry in
            guard entry.kind == .worksheet, let part = entry.part else { return false }
            return seen.insert(part).inserted
        }
        let width = context.limits.maxConcurrentPartReads
        let candidates = try await forEachPart(entries, width: width) { entry -> Candidate? in
            guard let part = entry.part else { return nil }
            let name: TextArgument = if case .value(let value) = entry.name { .sensitive(value) } else { .part(part) }
            do {
                let scan = try await SheetScanner.scan(part, of: package, context: context)
                guard scan.hasReadableCells, hasTail(scan) else { return nil }
                let related = try await KeepAreas.load(sheet: part, from: package, context: context)
                return Candidate(part: part, name: name, scan: scan, related: related)
            } catch is PartReadError {
                return nil  // A-05 names the sheet; the formulas on it are not known, which blocks the workbook below
            } catch is AnalysisMemoError {
                return nil  // the resolver asks the memo
            }
        }.compactMap { $0 }
        guard !candidates.isEmpty else { return RangeTallies(visible: visible) }

        // after all other reads: it has the last word on the limits
        guard case .resolved(let references) = try await FormatReferenceResolver.load(from: package, context: context)
        else { return RangeTallies(isBlocked: true) }

        let limits = context.limits
        let results = try await forEachPart(candidates, width: width) { candidate in
            // L2 refuses a rule of a pivot table that has no priority; `KeepAreas` passes over it
            let pivotsPass = try pivotTablesPass(candidate.part, package, context)
            return try count(
                candidate, visible, references.areas(on: candidate.part), limits, patchLimit, pivotsPass: pivotsPass
            ) {
                try package.stream(candidate.part)
            }
        }
        var found = RangeTallies(visible: visible)
        for result in results {
            switch result {
            case .success(let sheet): found.sheets.append(sheet)
            case .failure(let skipped): found.skipped.append(skipped.sheet)
            }
        }
        let hasWork = found.sheets.contains { sheet in
            sheet.tally.cells > 0 || sheet.tally.styledRows > 0 || sheet.tally.styledColumns > 0
        }
        if hasWork, let styles = try await FormatBlockCheck.unreadableStyles(of: package, context: context) {
            return RangeTallies(visible: visible, isBlocked: true, unreadableStyles: styles)
        }
        return found
    }

    /// Anything one of the operations could take. A sheet without data is most likely a blank form: only
    /// `RANGE-001.noData` takes its cells, and nobody the styles of its rows and columns.
    private static func hasTail(_ scan: SheetScan) -> Bool {
        if scan.tail.cells > 0 { return true }
        guard scan.boundary.maxRow > 0 else { return false }
        return scan.tail.styledRows > 0
            || scan.columns.contains { $0.style != nil && $0.last > scan.boundary.maxColumn }
    }

    private static func pivotTablesPass(
        _ sheet: PartName, _ package: any ReadOnlyPackage, _ context: AnalysisContext
    ) throws -> Bool {
        do {
            return try FormatBlockCheck.pivotTablesPass(of: sheet, in: package, context: context)
        } catch is PartReadError {
            return false
        }
    }

    private struct SkippedError: Error {
        let sheet: Skipped
    }

    private static func count(
        _ candidate: Candidate, _ visible: VisibleStyles, _ references: [KeepArea], _ limits: ReadLimits,
        _ patchLimit: Int, pivotsPass: Bool, open: () throws -> PartStream
    ) throws -> Result<Sheet, SkippedError> {
        func skipped(_ reason: Skipped.Reason) -> Result<Sheet, SkippedError> {
            .failure(SkippedError(sheet: Skipped(part: candidate.part, name: candidate.name, reason: reason)))
        }
        let scan = candidate.scan
        let boundary = scan.boundary
        // L2 reads the pivot tables of the sheet as well, and refuses a priority it cannot read
        if candidate.related.pivotPrioritiesUnknown || !pivotsPass { return skipped(.unexpectedMarkup) }
        // what lies inside the data protects nothing the rules could take
        let keep = Set(scan.protected + candidate.related.areas + references).filter {
            $0.area.lastRow > boundary.maxRow || $0.area.lastColumn > boundary.maxColumn
        }
        let basis = SheetBasis(
            boundary: boundary, styleClasses: visible.classes, fonts: visible.fonts, keep: Array(keep),
            merged: scan.protected.filter { $0.reason == .merge && $0.area.firstRow < $0.area.lastRow }.map(\.area))
        let input = scan.inputIsUnreadable || boundary.maxRow == 0 ? nil : scan.input.sorted()
        do {
            guard try SheetFrameCheck.passes(try open(), limits: limits) else { return skipped(.unexpectedMarkup) }
            let tally = try SheetCutter.count(
                basis: basis, input: input, in: try open(), limits: limits, patchLimit: patchLimit)
            return .success(
                Sheet(part: candidate.part, name: candidate.name, basis: basis, input: input, tally: tally))
        } catch let error as SheetCutError {
            switch error {
            case .splice(.cancelled): throw CancellationError()
            case .splice(.read(let reason)): return skipped(.unreadable(reason))
            default: return skipped(.unexpectedMarkup)
            }
        } catch let error as PartReadError {
            return skipped(.unreadable(error))
        }
    }
}

/// What stands in front of `sheetData`, where L2 is stricter than `SheetCutter`: one `cols` with its columns in order,
/// a `dimension` with a range, defaults of rows that are booleans. Reads no further than `sheetData`.
enum SheetFrameCheck {
    private static let sheetData = XMLName(.spreadsheetML, "sheetData")
    private static let columns = XMLName(.spreadsheetML, "cols")
    private static let column = XMLName(.spreadsheetML, "col")
    private static let dimension = XMLName(.spreadsheetML, "dimension")
    private static let defaults = XMLName(.spreadsheetML, "sheetFormatPr")
    private static let ref = XMLName(nil, "ref")
    private static let first = XMLName(nil, "min")
    private static let last = XMLName(nil, "max")
    private static let rowDefaults = ["zeroHeight", "thickTop", "thickBottom"].map { XMLName(nil, $0) }
    private static let names = Names([sheetData, columns, column, dimension, defaults, ref, first, last] + rowDefaults)

    static func passes(_ source: some ByteSource, limits: ReadLimits) throws -> Bool {
        var isSound = true
        var sawColumns = false
        var lastColumn = 0
        let handler = ElementStream(vocabulary: names.vocabulary) { depth, element in
            if element.name == names[column] {
                let range = (names.attribute(first, of: element), names.attribute(last, of: element))
                guard let from = range.0.flatMap(XMLValues.uint32), let to = range.1.flatMap(XMLValues.uint32),
                    from > lastColumn
                else {
                    isSound = false
                    return .stop
                }
                lastColumn = Int(to)
            }
            guard depth == 1 else { return .proceed }
            switch element.name {
            case names[sheetData]: return .stop
            case names[columns]:
                if sawColumns { isSound = false }
                sawColumns = true
            case names[dimension]:
                if !names.has(ref, in: element) { isSound = false }
            case names[defaults]:
                for name in rowDefaults {
                    if let value = names.attribute(name, of: element), XMLValues.boolean(value) == nil {
                        isSound = false
                    }
                }
            default: break
            }
            return isSound ? .proceed : .stop
        }
        _ = try readXML(source, vocabulary: names.vocabulary, limits: limits, handler: handler)
        return isSound
    }
}
