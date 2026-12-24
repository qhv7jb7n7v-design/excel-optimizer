import Foundation

// Length-preserving rewrite of parts (ADR-0011; design 2.6, section 4.4). The anonymizer's second way into
// Execution: not a ChangeSet of opportunities, but a set of parts whose content a `PartRewriter` streams anew,
// byte for byte as long as before. Everything else is the optimize path: gates, target ≠ source, space,
// SourceIntegrity, temporary file, writer, fsync, L1 (with L1-R1, L1-R2), the rewriter's audit, atomic commit.
// Every other part is copied raw (ADR-0001).

/// How a part is rewritten; the rewriter decides what each kind means. Not Codable: plans are not exported.
public enum RewriteKind: String, Sendable, CaseIterable {
    /// XML: only text nodes and attribute values change (L1-R2 proves it).
    case xml
    /// A picture: a placeholder of the same format, pixel size and byte length (L1-R3, the module's audit).
    case image
    /// Printer settings: the device name.
    case devmode
    /// Opaque content (VBA, OLE): a filler of the same length.
    case filler
}

/// Why a rewriter stopped. Never carries values of the workbook: the part's name is added by Execution, the
/// tag number counts start tags from 1.
public enum RewriteError: Error, Sendable, Equatable {
    /// Only UTF-8 XML is rewritten (as the edits of 0.2).
    case unsupportedEncoding
    /// The lexer and the parser disagree about a tag.
    case desync(tag: Int)
    /// A node longer than the text limit of ADR-0003: fail closed.
    case textTooLong(tag: Int)
    /// The content cannot be understood (a damaged picture, XML the lexer cannot follow).
    case unparseable
    case read(PartReadError)
    /// The task was cancelled, or the sink refused more bytes: stop and report this.
    case cancelled
}

/// One failure of the rewriter's own checks of the result (design 2.6, section 6, A-1, A-2). Counts only.
public struct RewriteAuditFailure: Sendable, Hashable, Codable {
    /// A stable token: `residue`, `oldSheetName`, …
    public let code: String
    public let part: PartName?
    public let count: Int

    public init(code: String, part: PartName?, count: Int) {
        self.code = code
        self.part = part
        self.count = count
    }
}

/// The module side of a rewrite (XLModules: the rules of F-07). Holds the key, if any: never Codable, never logged.
package protocol PartRewriter: Sendable {
    /// Streams `part` from `source` to `sink`. Must write exactly as many bytes as the part has; a different
    /// length is `ExecutionError.rewriteLengthChanged`. When `sink.write` throws, stop and throw `.cancelled`.
    /// Called on any thread, once per part and run; parts may be rewritten concurrently.
    func rewrite(_ part: PartName, kind: RewriteKind, from source: some ByteSource, to sink: some ByteSink)
        throws(RewriteError)
    /// After L1, before the commit: the module's checks of the whole result (residue). Empty = passed.
    func audit(result: any ReadOnlyPackage) async throws -> [RewriteAuditFailure]
}

/// Built by the module; every part not named is copied raw.
package struct RewritePlan: Sendable {
    package let parts: [PartName: RewriteKind]
    package let rewriter: any PartRewriter

    package init(parts: [PartName: RewriteKind], rewriter: any PartRewriter) {
        self.parts = parts
        self.rewriter = rewriter
    }
}

package struct RewriteRequest: Sendable {
    package let plan: RewritePlan
    /// `signedPackage` (П-4): the signature of the copy becomes invalid.
    package let granted: Set<WriteConfirmation>
    package let destination: OutputDestination
    /// The path the source was opened from, as in `ExecutionRequest`.
    package let source: URL

    package init(plan: RewritePlan, granted: Set<WriteConfirmation>, destination: OutputDestination, source: URL) {
        self.plan = plan
        self.granted = granted
        self.destination = destination
        self.source = source
    }
}

/// What a rewrite wrote: sizes only, no values.
public struct RewriteReport: Codable, Sendable, Equatable {
    public let target: URL
    public let sourceSize: Int64
    public let resultSize: Int64
    /// Of the source, as `SourceIntegrity` computed it and L1-8 confirmed before the commit.
    public let sourceSHA256: String
    /// One per rewritten part, sorted by part.
    public let parts: [RewrittenPart]
    public let becameZip64: Bool
    public let l1: L1Report
    public let codecs: String
    public let durations: PhaseDurations
    /// As in `ExecutionReport`.
    public var protectionLosses: [ProtectionLoss] = []
}

public struct RewrittenPart: Codable, Sendable, Hashable {
    public let part: PartName
    /// `RewriteKind.rawValue` (the kind itself is not Codable).
    public let kind: String
    public let compressedBefore: Int64
    public let compressedAfter: Int64
    /// Before and after: L1-R1 proved them equal.
    public let uncompressedSize: Int64
}

extension Executor {
    /// The free space a rewrite wants: the compressed result may grow (design 2.6, 3.4).
    static func rewriteSpace(sourceSize: Int64) -> Int64 {
        sourceSize + sourceSize / 4 + spareBytes
    }

    package static func rewrite(
        _ request: RewriteRequest, source: PreflightResult, progress: some ExecutionProgress
    ) async throws(ExecutionError) -> RewriteReport {
        try await rewrite(request, source: source, progress: progress, hooks: Hooks())
    }

    static func rewrite(
        _ request: RewriteRequest, source: PreflightResult, progress: some ExecutionProgress, hooks: Hooks
    ) async throws(ExecutionError) -> RewriteReport {
        let clock = ContinuousClock()
        guard let package = source.package as? ZipPackage, let context = source.context else {
            throw .sourceNotWritable
        }
        let plan = request.plan

        // 1. Gates: blockers as for any write; the content changes, so only a fully writable kind (.xlsb no)
        if !source.policy.writeBlockers.isEmpty { throw .blocked(source.policy.writeBlockers) }
        guard source.policy.writeScope == .full else { throw .sourceNotWritable }
        let missing = Set(source.policy.writeConfirmations).subtracting(request.granted)
        if !missing.isEmpty { throw .confirmationMissing(missing.sorted()) }

        // 2. Target ≠ source
        guard let sourceAtOpen = FileIdentity(package.file),
            FileIdentity(url: request.source) == sourceAtOpen
        else { throw .sourceChanged }
        let target = request.destination.target
        let overwrite =
            switch request.destination {
            case .sibling(_, let overwrite): overwrite
            case .replacementDirectory: true
            }
        try checkTarget(target, source: request.source, sourceAtOpen: sourceAtOpen, overwrite: overwrite)

        // 3. Space: the source and a quarter more
        let folder = target.deletingLastPathComponent()
        let needed = rewriteSpace(sourceSize: package.file.size)
        let available: Int64
        do throws(OutputFileError) {
            available = try hooks.availableSpace(folder)
        } catch {
            throw map(error, needed: needed, folder: folder, hooks: hooks)
        }
        guard available >= needed else { throw .diskFull(needed: needed, available: available) }
        if Task.isCancelled { throw .cancelled }

        // SourceIntegrity, always: a rewrite has no analysis run before it in Core
        let verifying = clock.now
        let size = package.file.size
        progress.report(.verifyingSource, done: 0, total: size)
        let integrity: SourceIntegrityReport
        do throws(SourceIntegrityError) {
            integrity = try SourceIntegrity.verify(source)
        } catch {
            switch error {
            case .notAnArchive: throw .sourceNotWritable
            case .io(let code): throw .io(errno: code)
            case .cancelled: throw .cancelled
            }
        }
        if !integrity.writeBlockers.isEmpty { throw .blocked(integrity.writeBlockers) }
        progress.report(.verifyingSource, done: size, total: size)
        let verified = clock.now
        if Task.isCancelled { throw .cancelled }

        // 4. The temporary file
        let temporary = try TemporaryFile.make(for: request.destination)
        progress.temporaryFile(temporary.url)
        var committed = false
        defer {
            if !committed { temporary.remove() } else { temporary.removeFolder() }
            progress.temporaryFile(nil)
        }
        let file: OutputFile
        do throws(OutputFileError) {
            file = try OutputFile(creating: temporary.url)
        } catch {
            throw map(error, needed: needed, folder: folder, hooks: hooks)
        }

        // 5. The writer
        let writer = ZipWriter(source: package.file, index: package.index, limits: context.limits)
        var unbounded = context.limits
        unbounded.maxCompressionRatio = .max
        unbounded.ratioCheckAfterBytes = .max
        let reader = ZipPackage(
            file: package.file, index: package.index, limits: unbounded,
            budget: DecompressionBudget(limit: SourceIntegrity.budgetBytes))
        let transformer = try PartTransformer(
            rewrite: plan, package: reader, xmlLimits: context.limits, writer: writer, bufferLimit: hooks.bufferLimit)
        let total = package.index.raw.entries.reduce(Int64(0)) { $0 + Int64($1.endOffset - $1.localOffset) }
        var throttle = Throttle(clock: clock)
        progress.report(.writing, done: 0, total: total)
        let written: ZipWriteResult
        do {
            written = try await writer.write(
                to: hooks.sink(file), actions: transformer.actions,
                replacement: { entry in
                    if let part = package.index.entries[entry].part { hooks.compressed(part) }
                    return try await transformer.replacement(entry)
                },
                progress: { done in
                    if throttle.due() { progress.report(.writing, done: done, total: total) }
                })
        } catch {
            transformer.cancelAll()
            throw map(error, needed: needed, folder: folder, hooks: hooks)
        }
        progress.report(.writing, done: total, total: total)
        if Task.isCancelled { throw .cancelled }

        // 6. On stable storage
        do throws(OutputFileError) {
            try file.synchronize()
            try file.close()
        } catch {
            throw map(error, needed: needed, folder: folder, hooks: hooks)
        }
        let wrote = clock.now
        if Task.isCancelled { throw .cancelled }

        var after: [Int: ZipWrittenEntry] = [:]
        for entry in written.entries { after[entry.sourceIndex] = entry }
        var parts: [RewrittenPart] = []
        for (part, kind) in plan.parts {
            guard let position = writer.entry(of: part), let written = after[position] else { continue }
            let info = package.index.entries[position]
            parts.append(
                RewrittenPart(
                    part: package.index.entries[position].part ?? part, kind: kind.rawValue,
                    compressedBefore: info.compressedSize, compressedAfter: Int64(written.compressedSize),
                    uncompressedSize: Int64(written.uncompressedSize)))
        }
        parts.sort { $0.part < $1.part }

        // 7. L1 with L1-R1 and L1-R2, then the rewriter's audit
        progress.report(.validating, done: 0, total: 2)
        let result: ReadOnlyFile
        do throws(FileOpenError) {
            result = try ReadOnlyFile(url: temporary.url)
        } catch {
            if case .io(let code) = error { throw .io(errno: code) }
            throw .io(errno: POSIXErrorCode.EIO.rawValue)
        }
        var l1: L1Report
        do throws(L1ValidationError) {
            l1 = try L1Validator.validate(
                result: result, source: source, sourceSHA256: integrity.sha256, rewritten: plan.parts)
        } catch {
            throw .cancelled
        }
        l1 = hooks.l1(l1)
        guard l1.passed else { throw .validationFailed(l1) }
        progress.report(.validating, done: 1, total: 2)
        if Task.isCancelled { throw .cancelled }
        try await audit(plan.rewriter, result: result, limits: unbounded)
        progress.report(.validating, done: 2, total: 2)
        let validated = clock.now
        if Task.isCancelled { throw .cancelled }

        // 8. Last checks and the commit
        progress.report(.committing, done: 0, total: 1)
        hooks.beforeCommit()
        guard FileIdentity(url: request.source) == sourceAtOpen else { throw .sourceChanged }
        try checkTarget(target, source: request.source, sourceAtOpen: sourceAtOpen, overwrite: overwrite)
        let protectionLosses = FileProtection.carry(from: package.file, to: result)
        try temporary.commit(to: target, overwrite: overwrite)
        committed = true
        FileCommit.synchronizeFolder(folder)
        progress.report(.committing, done: 1, total: 1)
        let done = clock.now

        func seconds(_ from: ContinuousClock.Instant, _ to: ContinuousClock.Instant) -> Fixed1 {
            let parts = (to - from).components
            return Fixed1(rounding: Double(parts.seconds) + Double(parts.attoseconds) / 1e18)
        }
        // 9. The report
        return RewriteReport(
            target: target, sourceSize: package.file.size, resultSize: written.size, sourceSHA256: integrity.sha256,
            parts: parts, becameZip64: written.becameZip64, l1: l1, codecs: Deflater.versions,
            durations: PhaseDurations(
                verifyingSource: seconds(verifying, verified), writing: seconds(verified, wrote),
                validating: seconds(wrote, validated), accounting: Fixed1(rounding: 0),
                committing: seconds(validated, done)),
            protectionLosses: protectionLosses)
    }

    /// The module's checks of the result, on the temporary file. An error of the audit itself fails closed.
    private static func audit(_ rewriter: any PartRewriter, result: ReadOnlyFile, limits: ReadLimits)
        async throws(ExecutionError)
    {
        let index: PackageIndex
        do throws(ZipStructureError) {
            index = try ZipArchiveReader.read(result, limits: limits)
        } catch {
            // L1-1 has just read it: the disk failed
            throw .io(errno: POSIXErrorCode.EIO.rawValue)
        }
        let package = ZipPackage(
            file: result, index: index, limits: limits, budget: DecompressionBudget(limit: SourceIntegrity.budgetBytes))
        let failures: [RewriteAuditFailure]
        do {
            failures = try await rewriter.audit(result: package)
        } catch is CancellationError {
            throw .cancelled
        } catch RewriteError.cancelled {
            throw .cancelled
        } catch {
            throw .auditFailed([RewriteAuditFailure(code: "auditError", part: nil, count: 0)])
        }
        if Task.isCancelled { throw .cancelled }
        if !failures.isEmpty { throw .auditFailed(failures) }
    }
}

// MARK: - Push to pull

/// Collects a rewritten part in memory, refusing anything past `limit`: a rewriter that writes more is stopped
/// before it can exhaust memory, and reported as `rewriteLengthChanged`.
final class BoundedSink: ByteSink {
    private let limit: Int64
    private(set) var bytes: [UInt8] = []
    private(set) var overflowed = false

    init(limit: Int64) {
        self.limit = limit
        bytes.reserveCapacity(Int(min(max(limit, 0), Deflater.bufferLimit)))
    }

    var bytesWritten: Int64 { Int64(bytes.count) }

    func write(_ chunk: UnsafeRawBufferPointer) throws {
        guard Int64(bytes.count) + Int64(chunk.count) <= limit else {
            overflowed = true
            throw RewriteError.cancelled
        }
        bytes.append(contentsOf: chunk)
    }
}

/// The rewriter pushes, the streamed deflate (zlib, parts above `Deflater.bufferLimit`) pulls: the rewriter runs
/// on a thread of its own and hands chunks over through a queue of at most `capacity` chunks.
final class RewritePipe: @unchecked Sendable {
    static let capacity = 4

    private let condition = NSCondition()
    // guarded by `condition`
    private var queue: [[UInt8]] = []
    private var head: [UInt8] = []
    private var headOffset = 0
    private var finished = false
    private var closed = false
    private var producerDone = false
    private var failure: RewriteError?
    private var count: Int64 = 0
    private var overflow = false
    private let limit: Int64

    init(limit: Int64) {
        self.limit = limit
    }

    /// Starts the rewriter on its own thread. `stream` is handed over: no one else touches it afterwards.
    func start(
        _ rewriter: any PartRewriter, part: PartName, kind: RewriteKind, stream: any ByteSource
    ) {
        let box = StreamBox(stream)
        let thread = Thread { [self] in
            let sink = PipeSink(self)
            var outcome: RewriteError?
            do throws(RewriteError) {
                try rewriter.rewrite(part, kind: kind, from: box.stream, to: sink)
            } catch {
                outcome = error
            }
            condition.lock()
            if failure == nil { failure = outcome }
            finished = true
            producerDone = true
            condition.broadcast()
            condition.unlock()
        }
        thread.stackSize = 4 << 20
        thread.start()
    }

    /// Producer side.
    fileprivate func push(_ bytes: UnsafeRawBufferPointer) throws {
        condition.lock()
        defer { condition.unlock() }
        if count + Int64(bytes.count) > limit {
            overflow = true
            throw RewriteError.cancelled
        }
        while queue.count >= Self.capacity, !closed { condition.wait() }
        if closed { throw RewriteError.cancelled }
        queue.append(Array(bytes))
        count += Int64(bytes.count)
        condition.broadcast()
    }

    fileprivate var written: Int64 {
        condition.lock()
        defer { condition.unlock() }
        return count
    }

    /// Consumer side: 0 at the end of the rewriter's output (or after it failed; see `outcome`).
    func pull(into buffer: UnsafeMutableRawBufferPointer) -> Int {
        if headOffset >= head.count {
            condition.lock()
            while queue.isEmpty, !finished { condition.wait() }
            if queue.isEmpty {
                condition.unlock()
                return 0
            }
            head = queue.removeFirst()
            headOffset = 0
            condition.broadcast()
            condition.unlock()
        }
        let take = min(buffer.count, head.count - headOffset)
        head.withUnsafeBytes { bytes in
            buffer.copyMemory(from: UnsafeRawBufferPointer(rebasing: bytes[headOffset..<(headOffset + take)]))
        }
        headOffset += take
        return take
    }

    /// Stops the producer (if it still runs) and waits for its thread to end.
    func close() {
        condition.lock()
        closed = true
        condition.broadcast()
        while !producerDone { condition.wait() }
        condition.unlock()
    }

    /// After `close`: what the rewriter reported, whether it wrote too much, and how much it wrote.
    var outcome: (failure: RewriteError?, overflowed: Bool, count: Int64) {
        condition.lock()
        defer { condition.unlock() }
        return (failure, overflow, count)
    }
}

private final class StreamBox: @unchecked Sendable {
    let stream: any ByteSource
    init(_ stream: any ByteSource) { self.stream = stream }
}

private final class PipeSink: ByteSink {
    private let pipe: RewritePipe
    init(_ pipe: RewritePipe) { self.pipe = pipe }
    var bytesWritten: Int64 { pipe.written }
    func write(_ bytes: UnsafeRawBufferPointer) throws { try pipe.push(bytes) }
}

/// The pipe as a source for `Deflater.stream`.
final class PipeSource: ByteSource {
    private let pipe: RewritePipe
    init(_ pipe: RewritePipe) { self.pipe = pipe }
    func read(into buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
        if Task.isCancelled { return 0 }
        return pipe.pull(into: buffer)
    }
}
