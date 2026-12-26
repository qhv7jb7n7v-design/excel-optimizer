import Foundation

// Dry run and savings estimate (design 2.2, section 6; E-01).
//
// The estimate is the write itself with another sink: the plan goes through `PartTransformer` (the same codec,
// the same cuts) to learn the compressed size and CRC of every replaced part, then through `ZipWriter` into a
// `CountingSink`. So `resultSize` is the size `Executor` writes, to the byte: headers, dropped descriptors, ZIP64.
//
// The cache (Р-1) keeps, per part and action, only numbers: compressed size, CRC, uncompressed size. Compressed
// data is not kept; Execution compresses again. A change of selection compresses only what the cache has not
// seen: the same part with the same action is never compressed twice. The final writer pass gets the cached
// sizes as zero-filled stand-ins of that length (the writer decides "strictly smaller" from sizes alone), so it
// reads the source for raw copies but does no compression.

/// What the codec made of one part with one action.
struct PartFigure: Sendable, Hashable {
    let compressed: Int64
    let crc32: UInt32
    let uncompressed: UInt64
    /// Of a sheet edit: what `Attribution` weighs its operations by.
    var sheet: SheetCounts?
    /// The same of an edit of another part with formulas.
    var formulas: FormulaPartTally?
    /// The same of an edit of the styles.
    var styles: StyleSheetTally?
}

struct FigureKey: Hashable, Sendable {
    let part: String  // `asciiLowercased`
    let action: PartAction
}

/// A rough figure before the dry run (design 2.2, 6.1): what the optimizers said in `heuristic`.
public struct HeuristicEstimate: Sendable, Hashable {
    /// Only for the selected opportunities that gave a figure.
    public let perOpportunity: [OpportunityID: SizeEstimate]
    /// Sum, not more than the source.
    public let bytes: Int64
    /// The lowest of the figures; 1.0 when there are none.
    public let confidence: Fixed1
}

/// Whose saving alone, and what it was measured with: PKG-001, the links with names, the merge of styles with the
/// unused ones.
private struct SeparateKey: Hashable {
    let id: OpportunityID
    let with: Set<OpportunityID>
}

struct MeasuredSaving: Sendable, Hashable {
    let bytes: Int64
    /// Of the links.
    let waiting: WaitingLinks?
}

public actor DryRun {
    private let package: ZipPackage
    private let reader: ZipPackage
    private let writer: ZipWriter
    nonisolated let sourceSize: Int64
    private let xmlLimits: ReadLimits
    private let planner: Planner
    private let bufferLimit: Int64
    private var figures: [FigureKey: PartFigure] = [:]
    /// What each operation saves alone, once measured. With PKG-001 selected it is what the operation adds to that:
    /// a part it edits or deletes would have been smaller anyway. The links are held by names, so their figure is
    /// what they add to the groups of names selected with them too.
    private var separate: [SeparateKey: MeasuredSaving] = [:]
    /// The selections estimated so far: `saved`, and the savings without the "service" line.
    private var known: [Set<OpportunityID>: (saved: Int64, savings: Int64)] = [:]
    /// PKG-001: the operation that only asks to compress parts again.
    private let recompression: OpportunityID?
    /// The operation that removes links, the groups of names, and the one basis of them.
    private let links: OpportunityID?
    private let names: Set<OpportunityID>
    /// STYLE-003 and STYLE-002: the merge is measured with the unused names gone, if they are selected.
    private let unusedStyles: OpportunityID?
    private let equalStyles: OpportunityID?
    private let basis: BookBasis?

    /// Compressions so far, in order, one entry per part and action: for tests and diagnostics.
    private(set) var compressionLog: [FigureKey] = []

    /// - Throws: `sourceNotWritable` when the source was rejected or opened without a package.
    public init(source: PreflightResult, planner: Planner) throws(ExecutionError) {
        try self.init(source: source, planner: planner, bufferLimit: Deflater.bufferLimit)
    }

    /// - Parameters:
    ///   - settled: parts that our codec has written, by `asciiLowercased` part name: they are not compressed once more
    ///     to learn that they do not get smaller.
    ///   - bufferLimit: parts above it are streamed; tests lower it to stream small ones.
    init(
        source: PreflightResult, planner: Planner, settled: [String: PartFigure] = [:],
        bufferLimit: Int64 = Deflater.bufferLimit
    ) throws(ExecutionError) {
        guard let package = source.package as? ZipPackage, let context = source.context else {
            throw .sourceNotWritable
        }
        self.package = package
        sourceSize = package.file.size
        self.planner = planner
        links = planner.opportunities.first(where: \.removesLinks)?.id
        recompression = planner.opportunities.first(where: \.onlyRecompresses)?.id
        names = Set(planner.opportunities.filter { $0.changeSet.book != nil && !$0.removesLinks }.map(\.id))
        unusedStyles = planner.opportunities.first { $0.changeSet.styles?.part == .unusedNames }?.id
        equalStyles = planner.opportunities.first { $0.changeSet.styles?.part == .equalNames }?.id
        basis = planner.opportunities.lazy.compactMap(\.changeSet.book).first?.basis
        self.bufferLimit = bufferLimit
        for (part, figure) in settled { figures[FigureKey(part: part, action: .recompressIfSmaller)] = figure }
        xmlLimits = context.limits
        writer = ZipWriter(source: package.file, index: package.index, limits: context.limits)
        // reads what SourceIntegrity verified, without the limit of compression ratio (as Execution does, Р-4)
        var unbounded = context.limits
        unbounded.maxCompressionRatio = .max
        unbounded.ratioCheckAfterBytes = .max
        reader = ZipPackage(
            file: package.file, index: package.index, limits: unbounded,
            budget: DecompressionBudget(limit: SourceIntegrity.budgetBytes))
    }

    /// Before the dry run of the selection, no I/O: what is known of the largest part of it that was estimated, and
    /// for the rest the savings alone, or the optimizers' own rough figures.
    public func heuristic(selection: Set<OpportunityID>) -> HeuristicEstimate {
        var perOpportunity: [OpportunityID: SizeEstimate] = [:]
        for opportunity in planner.opportunities where selection.contains(opportunity.id) {
            if let estimate = opportunity.heuristic(with: selection) { perOpportunity[opportunity.id] = estimate }
        }
        let base = known.filter { $0.key.isSubset(of: selection) }
            .max { ($0.key.count, $0.value.saved) < ($1.key.count, $1.value.saved) }
        let scales = guessScales(in: selection)
        var sum = base?.value.saved ?? 0
        for opportunity in planner.opportunities where selection.contains(opportunity.id) {
            if let base, base.key.contains(opportunity.id) { continue }
            let guess = opportunity.guess(with: selection, scale: scales[opportunity.id])
            sum += separate[separateKey(opportunity.id, selection)]?.bytes ?? guess
        }
        return HeuristicEstimate(
            perOpportunity: perOpportunity, bytes: min(sum, package.file.size),
            confidence: perOpportunity.values.map(\.confidence).min() ?? Fixed1(rounding: 1))
    }

    /// Every opportunity the planner knows: the "full" plan the UI shows first (Р-1).
    public func estimateAll() async throws(ExecutionError) -> SavingsEstimate {
        try await estimate(selection: Set(planner.opportunities.map(\.id)))
    }

    public func estimate(selection: Set<OpportunityID>) async throws(ExecutionError) -> SavingsEstimate {
        let plan: ExecutionPlan
        do throws(PlanError) {
            plan = try planner.plan(selection: selection)
        } catch {
            if case .blocked(let blockers) = error { throw .blocked(blockers) }
            throw .plan(error)
        }

        // 1. What the codec makes of every part, for what the cache has not seen
        try await learn(plan.changes.filter { $0.action != .delete })
        // 2. r(orig) of edited parts that PKG-001 also asked for (6.2)
        let originals = plan.changes.filter { $0.isMeasuredTwice }.map {
            PlannedChange(part: $0.part, action: .recompressIfSmaller, contributions: [])
        }
        try await learn(originals)

        // 3. The writer into a counter
        let transformer = try PartTransformer(
            plan: plan, package: reader, xmlLimits: xmlLimits, writer: writer, bufferLimit: bufferLimit)
        var stand: [Int: PartFigure] = [:]
        var sheets: [String: SheetCounts] = [:]
        var formulas: [String: FormulaPartTally] = [:]
        var styles: [String: StyleSheetTally] = [:]
        for change in plan.changes where change.action != .delete {
            guard let entry = writer.entry(of: change.part), let figure = figure(change.part, change.action) else {
                throw .unwritable(reason: "figureMissing")
            }
            stand[entry] = figure
            sheets[change.part.asciiLowercased] = figure.sheet
            formulas[change.part.asciiLowercased] = figure.formulas
            styles[change.part.asciiLowercased] = figure.styles
        }
        let written: ZipWriteResult
        do {
            written = try await writer.write(
                to: CountingSink(), actions: transformer.actions,
                replacement: { entry in
                    guard let figure = stand[entry] else { throw ExecutionError.unwritable(reason: "unplannedEntry") }
                    return Self.standIn(figure)
                })
        } catch {
            throw Self.map(error)
        }

        // 4. The report, as Execution builds it
        let parts = try outcomes(of: plan, written: written)
        var originalSizes: [String: Int64] = [:]
        for change in originals {
            if let figure = figure(change.part, .recompressIfSmaller) {
                originalSizes[change.part.asciiLowercased] = writer.recompressedSize(
                    of: change.part, compressed: figure.compressed, uncompressed: figure.uncompressed)
            }
        }
        let attributed = Attribution.summarize(
            plan: plan, outcomes: parts, originals: originalSizes, sheets: sheets, formulas: formulas,
            styles: styles, sourceSize: package.file.size, resultSize: written.size)
        known[Set(plan.selected)] = (
            package.file.size - written.size, attributed.savings.reduce(0) { $0 + $1.bytes }
        )
        return SavingsEstimate(
            selected: plan.selected, sourceSize: package.file.size, resultSize: written.size,
            savings: attributed.savings, overhead: attributed.overhead, parts: parts,
            becameZip64: written.becameZip64, book: plan.book, waiting: waiting(plan.book))
    }

    private func waiting(_ outcome: BookOutcome?) -> WaitingLinks? {
        guard let outcome, !outcome.waitingLinks.isEmpty, let basis else { return nil }
        var bytes: Int64 = 0
        for number in outcome.waitingLinks {
            let part = basis.links[Int(number) - 1].part
            for part in [part, part.relationshipsPart] {
                if let entry = writer.entry(of: part) { bytes += package.index.entries[entry].footprint }
            }
        }
        return WaitingLinks(count: outcome.waitingLinks.count, bytes: bytes)
    }

    /// The saving of one operation with nothing else selected (design 3.2, section 6), never below zero. Without the
    /// "service" line: every write drops those bytes, and a sum over the operations would count them many times.
    ///
    /// With PKG-001 in `selection` it is what the operation adds to it, and the links are measured with the groups of
    /// names in `selection` (design 4.2, section 6): what the others save without it is taken off, so that no byte is
    /// in both figures. Nothing is compressed for that but the edited parts, once.
    func measureSeparately(_ id: OpportunityID, in selection: Set<OpportunityID> = []) async throws(ExecutionError) {
        let key = separateKey(id, selection)
        guard separate[key] == nil else { return }
        let whole = try await estimate(selection: key.with.union([id]))
        var bytes = whole.savings.reduce(0) { $0 + $1.bytes }
        if !key.with.isEmpty {
            if known[key.with] == nil { _ = try await estimate(selection: key.with) }
            bytes -= known[key.with]?.savings ?? 0
        }
        separate[key] = MeasuredSaving(bytes: max(0, bytes), waiting: id == links ? whole.waiting : nil)
    }

    func isMeasured(_ id: OpportunityID, in selection: Set<OpportunityID>) -> Bool {
        separate[separateKey(id, selection)] != nil
    }

    /// The figures known so far that hold for this selection.
    func measured(in selection: Set<OpportunityID>) -> [OpportunityID: MeasuredSaving] {
        var known: [OpportunityID: MeasuredSaving] = [:]
        for id in planner.opportunities.map(\.id) { known[id] = separate[separateKey(id, selection)] }
        return known
    }

    /// What is left of the parts of each operation once PKG-001, selected too, has compressed them again: a module
    /// knows them only as they are in the source. No scale: not known yet, or nothing to change.
    func guessScales(in selection: Set<OpportunityID>) -> [OpportunityID: Double] {
        guard let recompression, selection.contains(recompression) else { return [:] }
        var scales: [OpportunityID: Double] = [:]
        for opportunity in planner.opportunities where opportunity.id != recompression {
            var before: Int64 = 0
            var after: Int64 = 0
            for part in opportunity.touchedParts {
                guard let figure = figure(part, .recompressIfSmaller), let entry = writer.entry(of: part) else {
                    continue
                }
                let compressed = package.index.entries[entry].compressedSize
                before += compressed
                after += min(compressed, figure.compressed)
            }
            if after < before { scales[opportunity.id] = Double(after) / Double(before) }
        }
        return scales
    }

    private func separateKey(_ id: OpportunityID, _ selection: Set<OpportunityID>) -> SeparateKey {
        var with: Set<OpportunityID> = []
        if id == links { with = names.intersection(selection) }
        if id == equalStyles, let unusedStyles, selection.contains(unusedStyles) { with = [unusedStyles] }
        if let recompression, id != recompression, selection.contains(recompression) { with.insert(recompression) }
        return SeparateKey(id: id, with: with)
    }

    /// What the cache knows of the unchanged parts of this plan compressed by our codec, `r(orig)` too, by
    /// `asciiLowercased` part name: the write does not measure it again.
    func originals(of plan: ExecutionPlan) -> [String: PartFigure] {
        var known: [String: PartFigure] = [:]
        for change in plan.changes where change.isMeasuredTwice || change.action == .recompressIfSmaller {
            known[change.part.asciiLowercased] = figure(change.part, .recompressIfSmaller)
        }
        return known
    }

    // MARK: The cache

    private func figure(_ part: PartName, _ action: PartAction) -> PartFigure? {
        figures[FigureKey(part: part.asciiLowercased, action: action)]
    }

    /// Compresses the parts with these actions that are not in the cache yet, through the same transformer as
    /// the write, in the physical order the window needs; nothing is written. Every figure is kept as soon as it is
    /// there: a cancelled estimate leaves what it has compressed to the next one.
    private func learn(_ changes: [PlannedChange]) async throws(ExecutionError) {
        let missing = changes.filter { figure($0.part, $0.action) == nil }
        guard !missing.isEmpty else { return }
        let plan = ExecutionPlan(selected: [], changes: missing, scope: .none, requiredConfirmations: [])
        let transformer = try PartTransformer(
            plan: plan, package: reader, xmlLimits: xmlLimits, writer: writer, bufferLimit: bufferLimit)
        let byEntry = PartTransformer.byEntry(missing, writer)
        do {
            for entry in package.index.physicalOrder {
                guard case .replace? = transformer.actions[entry],
                    let change = byEntry[entry]
                else { continue }
                if Task.isCancelled { throw ExecutionError.cancelled }
                var figure: PartFigure
                switch try await transformer.replacement(entry) {
                case .compressed(let bytes, let crc32, let size):
                    figure = PartFigure(compressed: Int64(bytes.count), crc32: crc32, uncompressed: size)
                case .stream(let produce):
                    let counter = CountingSink()
                    let summary = try produce(counter)
                    figure = PartFigure(
                        compressed: counter.bytesWritten, crc32: summary.crc32, uncompressed: summary.uncompressedSize)
                }
                figure.sheet = transformer.sheetCounts[entry]
                figure.formulas = transformer.formulaTallies[entry]
                figure.styles = transformer.styleTallies[entry]
                let key = FigureKey(part: change.part.asciiLowercased, action: change.action)
                figures[key] = figure
                compressionLog.append(key)
            }
        } catch {
            transformer.cancelAll()
            throw Self.map(error)
        }
        transformer.cancelAll()
    }

    /// Nothing but the length, CRC and size matter to the writer; the bytes go to a counter.
    private static func standIn(_ figure: PartFigure) -> ZipReplacementData {
        .stream { sink in
            let chunk = [UInt8](repeating: 0, count: 1 << 16)
            var left = Int(figure.compressed)
            while left > 0 {
                let count = min(left, chunk.count)
                try chunk.withUnsafeBytes { try sink.write(UnsafeRawBufferPointer(rebasing: $0[0..<count])) }
                left -= count
            }
            return ZipStreamSummary(crc32: figure.crc32, uncompressedSize: figure.uncompressed)
        }
    }

    // MARK: The report

    /// The same rows `Executor` reports (step 9): by the plan, from what the writer did.
    private func outcomes(of plan: ExecutionPlan, written: ZipWriteResult)
        throws(ExecutionError) -> [PartOutcome]
    {
        var after: [Int: ZipWrittenEntry] = [:]
        for entry in written.entries { after[entry.sourceIndex] = entry }
        var parts: [PartOutcome] = []
        for change in plan.changes {
            guard let position = writer.entry(of: change.part) else { continue }
            let info = package.index.entries[position]
            let result = after[position]
            let kind: PartOutcome.Kind =
                switch (change.action, result?.outcome) {
                case (.delete, _): .deleted
                case (.edit, _), (.editSheet, _), (.editFormulas, _), (.editStyles, _): .edited
                case (.recompressIfSmaller, .replaced?): .recompressed
                case (.recompressIfSmaller, _): .notSmaller
                }
            parts.append(
                PartOutcome(
                    part: change.part, kind: kind, compressedBefore: info.compressedSize,
                    compressedAfter: result.map { Int64($0.compressedSize) } ?? 0,
                    uncompressedBefore: info.uncompressedSize,
                    uncompressedAfter: result.map { Int64($0.uncompressedSize) } ?? 0,
                    footprintBefore: info.footprint))
        }
        return parts
    }

    static func map(_ error: any Error) -> ExecutionError {
        switch error {
        case let error as ExecutionError: error
        case let error as ZipWriterError:
            if case .cancelled = error { .cancelled } else { .unwritable(reason: "\(error)") }
        case is CancellationError: .cancelled
        default: .unwritable(reason: "dryRun")
        }
    }
}
