import Foundation

// The plan as writer actions and new entry data (design 2.2, 3.1–3.3): delete, recompress, splice + deflate;
// and, for a rewrite (ADR-0011), the content a `PartRewriter` streams anew at the same length. The patches of content
// fixes (ADR-0015) come ready: `ContentCutter` finds them before the write, so that a refusal names the fix.
//
// Codec (ADR-0002): libdeflate-9 for new content up to `Deflater.bufferLimit`, streamed zlib-6 above. For an
// edited part the size after the cuts decides; the cuts are located first. New content that would come out above the
// ratio limit of the reader is compressed again with its beginning stored (item 8 there). Buffered jobs are compressed ahead
// of the writer in a window: up to min(4, cores) parts and 256 MiB of input at once, a part over 64 MiB alone.
// The writer still writes in the physical order of the source, so the window never changes the output bytes.

/// What one replaced entry becomes; the plan's own description, in the terms of the writer.
struct PartJob: Sendable {
    let entry: Int
    let part: PartName
    /// nil: recompress the content as it is (PKG-001); otherwise the cuts of the edits.
    let edits: [SpliceEdit]?
    /// A rewrite (ADR-0011): `edits` is nil, the new content is the rewriter's and as long as the source's.
    var rewrite: PartRewrite? = nil
    /// A sheet edit (ADR-0012): `edits` is nil, `SheetCutter` finds the patches.
    var sheet: SheetEdit? = nil
    /// An edit of another part with formulas (ADR-0013): `edits` is nil, `FormulaPartCutter` finds the patches.
    var formulas: FormulaPartEdit? = nil
    /// An edit of the styles (ADR-0014): `edits` is nil, `StyleSheetCutter` finds the patches.
    var styles: StyleSheetEdit? = nil
    /// Content fixes (ADR-0015): `edits` is nil, `ContentCutter` found the patches before the write.
    var content: SplicePatchList? = nil
    /// Of the source part: the upper bound of the new content.
    let sourceSize: Int64
    let sourceCRC: UInt32
    /// New content (an edit, a rewrite) of a part that is within the ratio limit in the source: it must stay
    /// within. A part that is only recompressed is `ZipWriter.keepsSource`'s to decide.
    var staysReadable = false
}

extension ZipWriter {
    /// `r(orig)`: what recompression alone would leave of the part (design 2.2, 6.2); the source's size if it is kept.
    func recompressedSize(of part: PartName, compressed: Int64, uncompressed: UInt64) -> Int64 {
        guard let entry = entry(of: part),
            keepsSource(entry, compressed: UInt64(clamping: compressed), uncompressed: uncompressed)
        else { return compressed }
        return index.entries[entry].compressedSize
    }
}

struct PartRewrite: Sendable {
    let kind: RewriteKind
    let rewriter: any PartRewriter
}

/// What the operations took from one sheet, counted by the pass that found the patches: the weights of
/// `Attribution` (ADR-0012, item 5). Numbers only.
struct SheetCounts: Sendable, Hashable {
    var tally = SheetTally()
    var formats = FormatTally()
}

/// Where an edited part changes, found by its first pass.
enum LocatedChanges: Sendable {
    case cuts([SpliceRange])
    case patches(SplicePatchList, SheetCounts)
    case formulas(SplicePatchList, FormulaPartTally)
    case styles(SplicePatchList, StyleSheetTally)
    case content(SplicePatchList)

    /// How many bytes longer the new content is than the source; negative: shorter.
    var sizeChange: Int64 {
        switch self {
        case .cuts(let ranges): -ranges.reduce(0) { $0 + $1.length }
        case .patches(let patches, _), .formulas(let patches, _), .styles(let patches, _), .content(let patches):
            patches.sizeChange
        }
    }

    var sheet: SheetCounts? {
        if case .patches(_, let counts) = self { counts } else { nil }
    }

    var formulas: FormulaPartTally? {
        if case .formulas(_, let tally) = self { tally } else { nil }
    }

    var styles: StyleSheetTally? {
        if case .styles(_, let tally) = self { tally } else { nil }
    }

    /// The new content, and why it could not be read if the edges of a change were not where they should be.
    func applied(to stream: some ByteSource) -> (source: any ByteSource, failure: () -> SpliceError?) {
        switch self {
        case .cuts(let ranges):
            let source = SplicedSource(stream, ranges: ranges)
            return (source, { source.spliceFailure })
        case .patches(let patches, _), .formulas(let patches, _), .styles(let patches, _),
            .content(let patches):
            let source = PatchedSource(stream, patches: patches)
            return (source, { source.spliceFailure })
        }
    }
}

/// Compressed data ready for the writer.
struct CompressedPart: Sendable {
    let bytes: [UInt8]
    let crc32: UInt32
    let uncompressedSize: UInt64
    /// Of a sheet edit.
    var sheet: SheetCounts?
    /// Of an edit of another part with formulas.
    var formulas: FormulaPartTally?
    /// Of an edit of the styles.
    var styles: StyleSheetTally?
}

/// Not Sendable: the writer's task owns it; the compression tasks it starts get only Sendable values.
final class PartTransformer {
    static let windowBytes: Int64 = 256 << 20
    static let alonePart: Int64 = 64 << 20

    let actions: [Int: ZipEntryAction]
    private let jobs: [Int: PartJob]
    /// Jobs whose source fits the buffer, in physical order: the ones the window may start early.
    private let buffered: [PartJob]
    private var cursor = 0
    private var inFlight: [Int: (job: PartJob, task: Task<Result<CompressedPart, ExecutionError>, Never>)] = [:]
    private let package: ZipPackage
    private let xmlLimits: ReadLimits
    private let window: Int
    /// `Deflater.bufferLimit`; tests lower it to stream small parts.
    private let bufferLimit: Int64
    /// By entry: every sheet edit whose replacement was handed out.
    private(set) var sheetCounts: [Int: SheetCounts] = [:]
    /// By entry: every `editFormulas` whose replacement was handed out.
    private(set) var formulaTallies: [Int: FormulaPartTally] = [:]
    /// By entry: the `editStyles` whose replacement was handed out.
    private(set) var styleTallies: [Int: StyleSheetTally] = [:]

    /// The changes by directory entry; `init` refuses two changes of one part.
    static func byEntry(_ changes: [PlannedChange], _ writer: ZipWriter) -> [Int: PlannedChange] {
        var found: [Int: PlannedChange] = [:]
        for change in changes {
            if let entry = writer.entry(of: change.part) { found[entry] = change }
        }
        return found
    }

    /// - Parameters:
    ///   - package: the source, opened for these reads without the limit of compression ratio (Р-4: what
    ///     `SourceIntegrity` verified is read again).
    ///   - xmlLimits: limits of the XML parser that locates the cuts (analysis limits).
    ///   - known: what our codec makes of the unchanged parts, as far as that is known, by `asciiLowercased` part name.
    ///     A part that would be kept as it is after all is not compressed to find that out.
    ///   - window: how many parts are compressed at once at most.
    ///   - bufferLimit: parts above it are streamed.
    convenience init(
        plan: ExecutionPlan, package: ZipPackage, xmlLimits: ReadLimits, writer: ZipWriter,
        known: [String: PartFigure] = [:], window: Int = 4, bufferLimit: Int64 = Deflater.bufferLimit
    ) throws(ExecutionError) {
        var actions: [Int: ZipEntryAction] = [:]
        var jobs: [Int: PartJob] = [:]
        var kept: Set<Int> = []
        for change in plan.changes {
            guard let entry = writer.entry(of: change.part), let part = package.index.entries[entry].part else {
                throw .partNotInSource(change.part)
            }
            guard actions[entry] == nil, !kept.contains(entry) else {
                throw .plan(
                    .invalidOpportunity(
                        change.contributions.first?.opportunity ?? OpportunityID(rawValue: ""), .duplicatePart))
            }
            let info = package.index.entries[entry]
            var edits: [SpliceEdit]?
            var sheet: SheetEdit?
            var formulas: FormulaPartEdit?
            var styles: StyleSheetEdit?
            switch change.action {
            case .delete:
                actions[entry] = .delete
                continue
            case .recompressIfSmaller:
                if let figure = known[part.asciiLowercased],
                    writer.keepsSource(
                        entry, compressed: UInt64(clamping: figure.compressed), uncompressed: figure.uncompressed)
                {
                    kept.insert(entry)
                    continue
                }
                actions[entry] = .replace(onlyIfSmaller: true)
            case .edit(let list):
                actions[entry] = .replace(onlyIfSmaller: false)
                edits = list.map(\.spliceEdit)
            case .editSheet(let edit):
                actions[entry] = .replace(onlyIfSmaller: false)
                sheet = edit
            case .editFormulas(let edit):
                actions[entry] = .replace(onlyIfSmaller: false)
                formulas = edit
            case .editStyles(let edit):
                actions[entry] = .replace(onlyIfSmaller: false)
                styles = edit
            }
            var job = PartJob(
                entry: entry, part: part, edits: edits, sourceSize: info.uncompressedSize, sourceCRC: info.crc32)
            job.sheet = sheet
            job.formulas = formulas
            job.styles = styles
            job.staysReadable = change.action != .recompressIfSmaller && writer.isReadable(entry)
            jobs[entry] = job
        }
        self.init(
            actions: actions, jobs: jobs, package: package, xmlLimits: xmlLimits, window: window,
            bufferLimit: bufferLimit)
    }

    /// A rewrite (ADR-0011): every planned part is replaced by the rewriter's content; nothing is deleted.
    convenience init(
        rewrite plan: RewritePlan, package: ZipPackage, xmlLimits: ReadLimits, writer: ZipWriter,
        bufferLimit: Int64 = Deflater.bufferLimit
    ) throws(ExecutionError) {
        var actions: [Int: ZipEntryAction] = [:]
        var jobs: [Int: PartJob] = [:]
        for (name, kind) in plan.parts {
            guard let entry = writer.entry(of: name), let part = package.index.entries[entry].part else {
                throw .partNotInSource(name)
            }
            // two spellings of one part: the plan is not of this file
            guard actions[entry] == nil else { throw .unwritable(reason: "duplicatePart") }
            let info = package.index.entries[entry]
            actions[entry] = .replace(onlyIfSmaller: false)
            var job = PartJob(
                entry: entry, part: part, edits: nil, sourceSize: info.uncompressedSize, sourceCRC: info.crc32)
            job.rewrite = PartRewrite(kind: kind, rewriter: plan.rewriter)
            job.staysReadable = writer.isReadable(entry)
            jobs[entry] = job
        }
        self.init(actions: actions, jobs: jobs, package: package, xmlLimits: xmlLimits, bufferLimit: bufferLimit)
    }

    /// Content fixes (ADR-0015): the parts with patches are replaced, the others go.
    convenience init(
        content cuts: ContentCuts, package: ZipPackage, xmlLimits: ReadLimits, writer: ZipWriter, window: Int = 4,
        bufferLimit: Int64 = Deflater.bufferLimit
    ) throws(ExecutionError) {
        var actions: [Int: ZipEntryAction] = [:]
        var jobs: [Int: PartJob] = [:]
        for name in cuts.removed + cuts.parts.keys.sorted() {
            guard let entry = writer.entry(of: name), let part = package.index.entries[entry].part else {
                throw .partNotInSource(name)
            }
            guard actions[entry] == nil else { throw .unwritable(reason: "duplicatePart") }
            guard let patches = cuts.parts[name] else {
                actions[entry] = .delete
                continue
            }
            let info = package.index.entries[entry]
            actions[entry] = .replace(onlyIfSmaller: false)
            var job = PartJob(
                entry: entry, part: part, edits: nil, sourceSize: info.uncompressedSize, sourceCRC: info.crc32)
            job.content = patches
            job.staysReadable = writer.isReadable(entry)
            jobs[entry] = job
        }
        self.init(
            actions: actions, jobs: jobs, package: package, xmlLimits: xmlLimits, window: window,
            bufferLimit: bufferLimit)
    }

    private init(
        actions: [Int: ZipEntryAction], jobs: [Int: PartJob], package: ZipPackage, xmlLimits: ReadLimits,
        window: Int = 4, bufferLimit: Int64
    ) {
        self.bufferLimit = bufferLimit
        self.actions = actions
        self.jobs = jobs
        buffered = package.index.physicalOrder.compactMap { jobs[$0] }
            .filter { $0.sourceSize <= bufferLimit }
        self.package = package
        self.xmlLimits = xmlLimits
        let cores = ProcessInfo.processInfo.activeProcessorCount
        self.window = max(1, min(window, cores))
    }

    deinit {
        for item in inFlight.values { item.task.cancel() }
    }

    /// Stops every compression started ahead; called when the write ends early.
    func cancelAll() {
        for item in inFlight.values { item.task.cancel() }
        inFlight = [:]
    }

    /// The writer asks in physical order, once per replaced entry.
    func replacement(_ entry: Int) async throws -> ZipReplacementData {
        guard let job = jobs[entry] else { throw ExecutionError.unwritable(reason: "unplannedEntry") }
        guard job.sourceSize <= bufferLimit else { return try streamed(job) }
        fill()
        guard let running = inFlight.removeValue(forKey: entry) else {
            throw ExecutionError.unwritable(reason: "windowOutOfOrder")
        }
        let task = running.task
        let part = try await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }.get()
        sheetCounts[entry] = part.sheet
        formulaTallies[entry] = part.formulas
        styleTallies[entry] = part.styles
        fill()
        return .compressed(part.bytes, crc32: part.crc32, uncompressedSize: part.uncompressedSize)
    }

    // MARK: The window

    private func fill() {
        while cursor < buffered.count {
            let job = buffered[cursor]
            if !inFlight.isEmpty {
                let running = inFlight.values.map(\.job)
                if running.count >= window { return }
                if job.sourceSize > Self.alonePart { return }
                if running.contains(where: { $0.sourceSize > Self.alonePart }) { return }
                if running.reduce(job.sourceSize, { $0 + $1.sourceSize }) > Self.windowBytes { return }
            }
            let package = package
            let limits = xmlLimits
            let task = PartCompression.start(job, package: package, limits: limits)
            inFlight[job.entry] = (job, task)
            cursor += 1
        }
    }

    // MARK: Buffered: libdeflate-9

    /// The whole new content in memory, then one libdeflate call (≤ 256 MiB, ADR-0002).
    /// `located`: the changes, if they are known already.
    static func compress(
        _ job: PartJob, package: ZipPackage, limits: ReadLimits, located: LocatedChanges? = nil
    ) throws(ExecutionError) -> CompressedPart {
        if Task.isCancelled { throw .cancelled }
        var changes = located
        if changes == nil { changes = try locate(job, package: package, limits: limits) }
        let content: [UInt8]
        let crc: UInt32
        if let rewrite = job.rewrite {
            content = try rewritten(job, rewrite, package: package)
            crc = PartChecksum.crc32(content)
        } else if let changes {
            let edited = changes.applied(to: try open(job, package))
            content = try drain(edited.source, job: job, capacity: job.sourceSize + changes.sizeChange) {
                edited.failure()
            }
            crc = PartChecksum.crc32(content)
        } else {
            content = try drain(try open(job, package), job: job, capacity: job.sourceSize) { nil }
            crc = job.sourceCRC  // the stream checked it at its end
        }
        guard Int64(content.count) <= Deflater.bufferLimit else { throw .unwritable(reason: "bufferLimit") }
        if Task.isCancelled { throw .cancelled }
        var bytes = content.withUnsafeBytes { Deflater.compress($0) }
        let least = job.staysReadable ? limits.leastCompressedSize(uncompressed: Int64(content.count)) : 0
        var prefix = StoredPrefix(size: Int64(content.count))
        while prefix.grow(from: Int64(bytes.count), to: least) {
            if Task.isCancelled { throw .cancelled }
            bytes = content.withUnsafeBytes { Deflater.compress($0, storedPrefix: Int(prefix.length)) }
        }
        return CompressedPart(
            bytes: bytes, crc32: crc, uncompressedSize: UInt64(content.count), sheet: changes?.sheet,
            formulas: changes?.formulas, styles: changes?.styles)
    }

    /// The rewriter's content in memory, exactly as long as the source part (ADR-0011).
    private static func rewritten(_ job: PartJob, _ rewrite: PartRewrite, package: ZipPackage) throws(ExecutionError)
        -> [UInt8]
    {
        let stream = try open(job, package)
        let sink = BoundedSink(limit: job.sourceSize)
        do throws(RewriteError) {
            try rewrite.rewriter.rewrite(job.part, kind: rewrite.kind, from: stream, to: sink)
        } catch {
            if sink.overflowed { throw .rewriteLengthChanged(job.part) }
            throw map(error, part: job.part)
        }
        if Task.isCancelled { throw .cancelled }
        guard sink.bytesWritten == job.sourceSize, !sink.overflowed else { throw .rewriteLengthChanged(job.part) }
        return sink.bytes
    }

    static func map(_ error: RewriteError, part: PartName) -> ExecutionError {
        switch error {
        case .cancelled: Task.isCancelled ? .cancelled : .rewriteFailed(part, .cancelled)
        case .read(let read): map(read, part: part)
        default: .rewriteFailed(part, error)
        }
    }

    private static func drain(
        _ source: some ByteSource, job: PartJob, capacity: Int64, splice: () -> SpliceError?
    ) throws(ExecutionError) -> [UInt8] {
        var content: [UInt8] = []
        content.reserveCapacity(Int(min(max(capacity, 0), Deflater.bufferLimit)))
        var chunk = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            if Task.isCancelled { throw .cancelled }
            var outcome: Result<Int, PartReadError> = .success(0)
            chunk.withUnsafeMutableBytes { buffer in
                do throws(PartReadError) {
                    outcome = .success(try source.read(into: buffer))
                } catch {
                    outcome = .failure(error)
                }
            }
            switch outcome {
            case .success(0): return content
            case .success(let count): content += chunk[0..<count]
            case .failure(let error):
                if let failure = splice() { throw map(failure, part: job.part) }
                throw map(error, part: job.part)
            }
            if Int64(content.count) > Deflater.bufferLimit { throw .unwritable(reason: "bufferLimit") }
        }
    }

    // MARK: Streamed: zlib-6

    /// Parts above the buffer: the cuts are located now, the data streams when the writer pulls it.
    private func streamed(_ job: PartJob) throws -> ZipReplacementData {
        let package = package
        if let rewrite = job.rewrite { return Self.streamedRewrite(job, rewrite, package: package, limits: xmlLimits) }
        let changes = try Self.locate(job, package: package, limits: xmlLimits)
        sheetCounts[job.entry] = changes?.sheet
        formulaTallies[job.entry] = changes?.formulas
        styleTallies[job.entry] = changes?.styles
        if let changes, job.sourceSize + changes.sizeChange <= bufferLimit {
            // small enough after the cuts: the buffered codec, as the dry run decides it too
            return Self.wrap(try Self.compress(job, package: package, limits: xmlLimits, located: changes))
        }
        let newSize = job.sourceSize + (changes?.sizeChange ?? 0)
        let least = job.staysReadable ? xmlLimits.leastCompressedSize(uncompressed: newSize) : 0
        return Self.stream(size: newSize, least: least) { sink, storedPrefix in
            let stream = try Self.open(job, package)
            let edited = changes?.applied(to: stream)
            let counted =
                if let edited {
                    CountingSource(edited.source, checksum: true)
                } else {
                    CountingSource(stream, checksum: false)
                }
            do {
                _ = try Deflater.stream(from: counted, to: sink, storedPrefix: storedPrefix) { Task.isCancelled }
            } catch let error as PartReadError {
                if let failure = edited?.failure() { throw Self.map(failure, part: job.part) }
                throw Self.map(error, part: job.part)
            } catch DeflaterError.cancelled {
                throw ExecutionError.cancelled
            } catch DeflaterError.zlib(let code) {
                throw ExecutionError.unwritable(reason: "zlib\(code)")
            }
            return ZipStreamSummary(
                crc32: edited == nil ? job.sourceCRC : counted.crc32, uncompressedSize: UInt64(counted.count))
        }
    }

    /// Above the buffer: the rewriter runs on a thread of its own and the deflate pulls from it (`RewritePipe`).
    private static func streamedRewrite(
        _ job: PartJob, _ rewrite: PartRewrite, package: ZipPackage, limits: ReadLimits
    ) -> ZipReplacementData {
        let least = job.staysReadable ? limits.leastCompressedSize(uncompressed: job.sourceSize) : 0
        return stream(size: job.sourceSize, least: least) { sink, storedPrefix in
            let stream = try Self.open(job, package)
            let pipe = RewritePipe(limit: job.sourceSize)
            pipe.start(rewrite.rewriter, part: job.part, kind: rewrite.kind, stream: stream)
            let counted = CountingSource(PipeSource(pipe), checksum: true)
            var deflateFailure: (any Error)?
            do {
                _ = try Deflater.stream(from: counted, to: sink, storedPrefix: storedPrefix) { Task.isCancelled }
            } catch {
                deflateFailure = error
            }
            pipe.close()
            let outcome = pipe.outcome
            if Task.isCancelled { throw ExecutionError.cancelled }
            if outcome.overflowed { throw ExecutionError.rewriteLengthChanged(job.part) }
            // the deflate's failure first: a full disk stops the rewriter, which then reports `.cancelled`
            switch deflateFailure {
            case nil: break
            case DeflaterError.cancelled?: throw ExecutionError.cancelled
            case DeflaterError.zlib(let code)?: throw ExecutionError.unwritable(reason: "zlib\(code)")
            case let error?: throw error  // the sink's own: the output file
            }
            if let failure = outcome.failure { throw Self.map(failure, part: job.part) }
            guard counted.count == job.sourceSize, outcome.count == job.sourceSize else {
                throw ExecutionError.rewriteLengthChanged(job.part)
            }
            return ZipStreamSummary(crc32: counted.crc32, uncompressedSize: UInt64(counted.count))
        }
    }

    /// `attempt` streams the whole content, so many bytes of it stored. The first `least` bytes of the result are
    /// held back until they are all there: only then is the part within the ratio limit; otherwise the content is
    /// streamed again with a longer stored beginning.
    private static func stream(
        size: Int64, least: Int64,
        attempt: @escaping (_ sink: any ByteSink, _ storedPrefix: Int64) throws -> ZipStreamSummary
    ) -> ZipReplacementData {
        .stream { sink in
            var prefix = StoredPrefix(size: size)
            while true {
                let held = HoldingSink(sink, least: least)
                let summary = try attempt(held, prefix.length)
                if held.isReleased { return summary }
                guard prefix.grow(from: held.bytesWritten, to: least) else {
                    throw ExecutionError.unwritable(reason: "ratioLimit")  // all stored is never too small
                }
            }
        }
    }

    private static func wrap(_ part: CompressedPart) -> ZipReplacementData {
        .compressed(part.bytes, crc32: part.crc32, uncompressedSize: part.uncompressedSize)
    }

    // MARK: Reading

    private static func open(_ job: PartJob, _ package: ZipPackage) throws(ExecutionError) -> PartStream {
        do throws(PartReadError) {
            return try package.stream(job.part)
        } catch {
            throw map(error, part: job.part)
        }
    }

    /// The first pass over an edited part; nil if the job edits nothing.
    private static func locate(
        _ job: PartJob, package: ZipPackage, limits: ReadLimits
    ) throws(ExecutionError) -> LocatedChanges? {
        if let patches = job.content { return .content(patches) }
        if let sheet = job.sheet {
            let stream = try open(job, package)
            do throws(SheetCutError) {
                let found = try SheetCutter.locate(sheet, in: stream, limits: limits)
                return .patches(found.patches, SheetCounts(tally: found.tally, formats: found.formats))
            } catch {
                throw map(error, part: job.part)
            }
        }
        if let formulas = job.formulas {
            let stream = try open(job, package)
            do throws(FormulaPartCutError) {
                let found = try FormulaPartCutter.locate(formulas, in: stream, limits: limits)
                return .formulas(found.patches, found.tally)
            } catch {
                throw map(error, part: job.part)
            }
        }
        if let styles = job.styles {
            let stream = try open(job, package)
            do throws(StyleSheetCutError) {
                let found = try StyleSheetCutter.locate(styles, in: stream, limits: limits)
                return .styles(found.patches, found.tally)
            } catch {
                throw map(error, part: job.part)
            }
        }
        guard let edits = job.edits else { return nil }
        let stream = try open(job, package)
        do throws(SpliceError) {
            return .cuts(try XMLSplice.locate(edits, in: stream, limits: limits))
        } catch {
            throw map(error, part: job.part)
        }
    }

    /// The plan is not of this sheet, whatever the way it shows (ADR-0012, item 2).
    static func map(_ error: SheetCutError, part: PartName) -> ExecutionError {
        switch error {
        case .splice(let splice): map(splice, part: part)
        case .countsDiffer, .unexpectedMarkup, .tooManyPatches, .tooManyRules, .invalidEdit:
            .plan(.spliceFailed(part: part, .countsDiffer))
        }
    }

    /// The same for a part with formulas (ADR-0013, item 3).
    static func map(_ error: FormulaPartCutError, part: PartName) -> ExecutionError {
        switch error {
        case .splice(let splice): map(splice, part: part)
        case .countsDiffer, .unexpectedMarkup, .numberInUnknownPlace, .tooManyPatches, .invalidEdit:
            .plan(.spliceFailed(part: part, .countsDiffer))
        }
    }

    /// The same for the styles (ADR-0014).
    static func map(_ error: StyleSheetCutError, part: PartName) -> ExecutionError {
        switch error {
        case .splice(let splice): map(splice, part: part)
        case .countsDiffer, .unexpectedMarkup, .invalidNumber, .sampleInUse, .tooManyPatches, .invalidEdit:
            .plan(.spliceFailed(part: part, .countsDiffer))
        }
    }

    static func map(_ error: PartReadError, part: PartName) -> ExecutionError {
        switch error {
        case .io(let code): .io(errno: code)
        // SourceIntegrity passed, so the file has changed under us
        case .crcMismatch, .sizeMismatch, .inflate: .sourceChanged
        case .missing, .limitExceeded, .xml, .dtdForbidden: .sourcePartUnreadable(part)
        }
    }

    static func map(_ error: SpliceError, part: PartName) -> ExecutionError {
        switch error {
        case .read(let read): map(read, part: part)
        case .unsupportedEncoding: .plan(.spliceFailed(part: part, .notUTF8))
        case .desync: .plan(.spliceFailed(part: part, .desync))
        case .matchCount: .plan(.spliceFailed(part: part, .matchCount))
        case .overlap: .plan(.spliceFailed(part: part, .overlappingRanges))
        case .cancelled: .cancelled
        }
    }
}

/// Starts one buffered job off the writer's task. A `Result` and no typed throws inside the closure: the
/// region-based isolation checker of Swift 6.3 cannot check a throwing closure of a non-Sendable class here.
enum PartCompression {
    static func start(_ job: PartJob, package: ZipPackage, limits: ReadLimits)
        -> Task<Result<CompressedPart, ExecutionError>, Never>
    {
        Task { @Sendable in run(job, package: package, limits: limits) }
    }

    static func run(_ job: PartJob, package: ZipPackage, limits: ReadLimits) -> Result<CompressedPart, ExecutionError> {
        do throws(ExecutionError) {
            return .success(try PartTransformer.compress(job, package: package, limits: limits))
        } catch {
            return .failure(error)
        }
    }
}

/// How much of a part goes out as stored blocks, so that the part is not compressed beyond the ratio limit of the
/// reader (ADR-0002, item 8). The first step covers what is missing and a little more, for what the beginning took
/// when it was compressed; if that was more, the next step goes by what the last one brought.
struct StoredPrefix {
    /// Of the uncompressed content.
    let size: Int64
    private(set) var length: Int64 = 0
    /// The compressed size with nothing stored.
    private var usual: Int64 = 0

    init(size: Int64) { self.size = size }

    /// False if `compressed`, made with the current length, is enough, or there is nothing left to store.
    mutating func grow(from compressed: Int64, to least: Int64) -> Bool {
        guard compressed < least, length < size else { return false }
        if length == 0 { usual = compressed }
        let missing = least - usual
        let gained = compressed - usual
        // at most eight times as long: the first bytes say little about the rest
        let wanted = length == 0 ? missing : gained > 0 ? min(missing * length / gained, 8 * length) : 2 * length
        length = min(size, wanted + wanted / 64 + 64)
        return true
    }
}

/// Passes nothing on until `least` bytes have come (at most 1/200 of a part of 4 GiB: 21 MiB), then everything.
final class HoldingSink: ByteSink {
    private let sink: any ByteSink
    private let least: Int64
    private var held: [UInt8] = []
    private(set) var isReleased: Bool
    private(set) var bytesWritten: Int64 = 0

    init(_ sink: any ByteSink, least: Int64) {
        self.sink = sink
        self.least = least
        isReleased = least <= 0
    }

    func write(_ bytes: UnsafeRawBufferPointer) throws {
        bytesWritten += Int64(bytes.count)
        if isReleased { return try sink.write(bytes) }
        held += bytes
        guard bytesWritten >= least else { return }
        isReleased = true
        try sink.write(held)
        held = []
    }
}

/// Counts what passes and, on request, its CRC-32: the size and checksum of a streamed edited part.
private final class CountingSource: ByteSource {
    private let source: any ByteSource
    private let checksum: Bool
    private(set) var count: Int64 = 0
    private var state = PartChecksum.start

    init(_ source: some ByteSource, checksum: Bool) {
        self.source = source
        self.checksum = checksum
    }

    var crc32: UInt32 { PartChecksum.finish(state) }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
        let read = try source.read(into: buffer)
        count += Int64(read)
        if checksum, read > 0 {
            state = PartChecksum.update(state, UnsafeRawBufferPointer(rebasing: buffer[..<read]))
        }
        return read
    }
}

/// CRC-32 (ISO 3309, as in ZIP) of new content: XLCore has no zlib, and only edited parts need it —
/// `.rels`, `[Content_Types].xml` and sheets with printer settings. Slicing by 8.
enum PartChecksum {
    static let start: UInt32 = 0xFFFF_FFFF

    static func crc32(_ bytes: [UInt8]) -> UInt32 {
        finish(bytes.withUnsafeBytes { update(start, $0) })
    }

    static func finish(_ state: UInt32) -> UInt32 { ~state }

    static func update(_ state: UInt32, _ bytes: UnsafeRawBufferPointer) -> UInt32 {
        var crc = state
        var index = 0
        let count = bytes.count
        tables.withUnsafeBufferPointer { table in
            while count - index >= 8 {
                let one =
                    crc
                    ^ (UInt32(bytes[index]) | UInt32(bytes[index + 1]) << 8 | UInt32(bytes[index + 2]) << 16
                        | UInt32(bytes[index + 3]) << 24)
                let two =
                    UInt32(bytes[index + 4]) | UInt32(bytes[index + 5]) << 8 | UInt32(bytes[index + 6]) << 16
                    | UInt32(bytes[index + 7]) << 24
                crc =
                    table[7 * 256 + Int(one & 0xFF)] ^ table[6 * 256 + Int((one >> 8) & 0xFF)]
                    ^ table[5 * 256 + Int((one >> 16) & 0xFF)] ^ table[4 * 256 + Int(one >> 24)]
                    ^ table[3 * 256 + Int(two & 0xFF)] ^ table[2 * 256 + Int((two >> 8) & 0xFF)]
                    ^ table[1 * 256 + Int((two >> 16) & 0xFF)] ^ table[Int(two >> 24)]
                index += 8
            }
            while index < count {
                crc = table[Int((crc ^ UInt32(bytes[index])) & 0xFF)] ^ (crc >> 8)
                index += 1
            }
        }
        return crc
    }

    private static let tables: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 8 * 256)
        for byte in 0..<256 {
            var value = UInt32(byte)
            for _ in 0..<8 { value = value & 1 == 1 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1 }
            table[byte] = value
        }
        for byte in 0..<256 {
            for slice in 1..<8 {
                let previous = table[(slice - 1) * 256 + byte]
                table[slice * 256 + byte] = table[Int(previous & 0xFF)] ^ (previous >> 8)
            }
        }
        return table
    }()
}
