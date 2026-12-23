import Foundation

// Execution (F-09; design 2.2, section 4; ADR-0010): the only code that writes a workbook (rule 4 of CLAUDE.md).
// Gates → target ≠ source → free space → SourceIntegrity → temporary file → writer → fsync → L1 → L2 of the
// sheets changed by rule → source and target checked again → atomic commit. The source is only read (НФТ-1); the result exists whole or not at all
// (НФТ-2): the temporary file is removed on every way out but the commit.

public struct ExecutionRequest: Sendable {
    /// From `Planner.plan`; the gates are checked again here.
    public let plan: ExecutionPlan
    public let granted: Set<WriteConfirmation>
    public let destination: OutputDestination
    /// The path the source was opened from: the target is compared with it, and it must still lead to the
    /// file that was read when the result is committed.
    public let source: URL
    /// No preliminary dry run is needed to learn that a selection is useless (В-2, review 2.4–2.5): when nothing
    /// is worth writing (`isWorthWriting`: no selected opportunity takes a byte off, and none is `tidy` with
    /// something to change, ADR-0012 §4), the result is not committed and the run ends with
    /// `ExecutionError.nothingToGain` (the temporary file is removed, the target is never created).
    public let requireSaving: Bool

    public init(
        plan: ExecutionPlan, granted: Set<WriteConfirmation>, destination: OutputDestination, source: URL,
        requireSaving: Bool = false
    ) {
        self.plan = plan
        self.granted = granted
        self.destination = destination
        self.source = source
        self.requireSaving = requireSaving
    }
}

public enum OutputDestination: Sendable, Equatable {
    /// CLI: the temporary file next to the target, then an atomic rename; an existing target only with `overwrite`.
    case sibling(URL, overwrite: Bool)
    /// App: the URL of `NSSavePanel`, which has already asked about replacing; the temporary file goes to the
    /// item replacement directory of the target's volume (the Sandbox grants the URL, not its folder).
    case replacementDirectory(URL)

    public var target: URL {
        switch self {
        case .sibling(let url, _), .replacementDirectory(let url): url
        }
    }
}

public enum ExecutionPhase: String, Codable, Sendable, CaseIterable {
    case verifyingSource, writing, validating, committing
}

/// Reported at the start and end of each phase and, while writing, at most ten times a second.
public protocol ExecutionProgress: Sendable {
    func report(_ phase: ExecutionPhase, done: Int64, total: Int64)
    /// The temporary file while it exists, then nil: the CLI removes it on a second SIGINT.
    func temporaryFile(_ url: URL?)
}

extension ExecutionProgress {
    public func temporaryFile(_ url: URL?) {}
}

/// No progress wanted.
public struct NoExecutionProgress: ExecutionProgress {
    public init() {}
    public func report(_ phase: ExecutionPhase, done: Int64, total: Int64) {}
}

public enum ExecutionError: Error, Sendable, Equatable {
    case blocked([WriteBlocker])
    case confirmationMissing([WriteConfirmation])
    /// Conflict, scope, a splice that does not match.
    case plan(PlanError)
    case targetIsSource, targetExists, targetNotRegularFile
    case diskFull(needed: Int64, available: Int64)
    /// Write, fsync, rename; ENOSPC while writing is `diskFull`.
    case io(errno: Int32)
    /// The source changed between the check and the commit: its path leads elsewhere, or a part no longer reads.
    case sourceChanged
    case validationFailed(L1Report)
    /// L2: a sheet of the copy shows or computes something else than the source, or that could not be ruled out.
    case semanticsChanged(L2Report)
    case cancelled
    /// The source was rejected or opened without a package: analysis only.
    case sourceNotWritable
    /// The plan names a part the source does not have: the plan is of another file.
    case partNotInSource(PartName)
    /// A part to edit or recompress cannot be read within the limits (XML error, DTD, limit).
    case sourcePartUnreadable(PartName)
    /// The new content of an edited part compresses beyond the ratio limit at every level: our own reader would
    /// refuse the copy, so it is not made. Found by the dry run and by the write, before L1.
    case partOverReadLimit(PartName)
    /// The App's temporary folder on the target's volume is not available (another volume, network drive):
    /// "choose a folder on this Mac" (design 2.2, 4.3).
    case replacementDirectoryUnavailable
    /// The writer refused the plan (a part of 4 GiB, a damaged ZIP64 field): an error of the plan, not the user's.
    case unwritable(reason: String)
    /// `requireSaving`: the write, L1 and L2 went through, but the copy is not worth writing, so nothing was
    /// committed. The report is what would have been written (`target` was not created).
    case nothingToGain(ExecutionReport)
    // ADR-0011: rewrite (`Executor.rewrite`)
    /// The rewriter wrote more or fewer bytes than the part has; found before L1.
    case rewriteLengthChanged(PartName)
    case rewriteFailed(PartName, RewriteError)
    /// The rewriter's checks of the result found something (residue): nothing is committed.
    case auditFailed([RewriteAuditFailure])
}

public enum Executor {
    /// The free space wanted besides the size of the source: cuts only remove, a replacement only happens when
    /// smaller, and the `sqref` that RANGE-003 makes longer compress to little; plus room for the file system.
    public static let spareBytes: Int64 = 16 << 20

    /// - Parameter integrity: the report of `SourceIntegrity` if it already ran (after analysis); otherwise it
    ///   runs now, as the phase `verifyingSource`.
    public static func execute(
        _ request: ExecutionRequest, source: PreflightResult, integrity: SourceIntegrityReport? = nil,
        progress: some ExecutionProgress
    ) async throws(ExecutionError) -> ExecutionReport {
        try await execute(request, source: source, integrity: integrity, progress: progress, hooks: Hooks())
    }

    /// Points where tests break a run: a full disk, a failing L1, a change of the source before the commit.
    struct Hooks {
        var availableSpace: (URL) throws(OutputFileError) -> Int64 = { url throws(OutputFileError) in
            try OutputFile.availableSpace(at: url)
        }
        var sink: (OutputFile) -> any PositionalByteSink = { $0 }
        /// The finished temporary file, before any check reads it (tests replace it).
        var written: (URL) -> Void = { _ in }
        var l1: (L1Report) -> L1Report = { $0 }
        var l2: (L2Report?) -> L2Report? = { $0 }
        var beforeCommit: () -> Void = {}
        /// A part's content was compressed for the result or for `r(orig)` (tests: each part once).
        var compressed: (PartName) -> Void = { _ in }
    }

    static func execute(
        _ request: ExecutionRequest, source: PreflightResult, integrity known: SourceIntegrityReport?,
        progress: some ExecutionProgress, hooks: Hooks
    ) async throws(ExecutionError) -> ExecutionReport {
        let clock = ContinuousClock()
        guard let package = source.package as? ZipPackage, let context = source.context else {
            throw .sourceNotWritable
        }
        let plan = request.plan

        // 1. Gates, again: the plan may have been made before the user answered
        try gate(plan, policy: source.policy, granted: request.granted)
        if let known, !known.writeBlockers.isEmpty { throw .blocked(known.writeBlockers) }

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

        // 3. Space on the target's volume
        let folder = target.deletingLastPathComponent()
        let needed = package.file.size + spareBytes
        let available: Int64
        do throws(OutputFileError) {
            available = try hooks.availableSpace(folder)
        } catch {
            throw map(error, needed: needed, folder: folder, hooks: hooks)
        }
        guard available >= needed else { throw .diskFull(needed: needed, available: available) }
        try checkCancellation()

        // SourceIntegrity: CRC of every part and SHA-256, unless it ran after analysis
        let verifying = clock.now
        let size = package.file.size
        // after `OptimizationSession.verifySource` the phase is not repeated
        if known == nil { progress.report(.verifyingSource, done: 0, total: size) }
        let integrity: SourceIntegrityReport
        if let known {
            integrity = known
        } else {
            do throws(SourceIntegrityError) {
                integrity = try SourceIntegrity.verify(source)
            } catch {
                switch error {
                case .notAnArchive: throw .sourceNotWritable
                case .io(let code): throw .io(errno: code)
                case .cancelled: throw .cancelled
                }
            }
        }
        if !integrity.writeBlockers.isEmpty { throw .blocked(integrity.writeBlockers) }
        if known == nil { progress.report(.verifyingSource, done: size, total: size) }
        let verified = clock.now
        try checkCancellation()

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

        // 5. The writer, with the compression window ahead of it
        let writer = ZipWriter(source: package.file, index: package.index, limits: context.limits)
        // reads again what SourceIntegrity verified, so without the limit of compression ratio (Р-4)
        var unbounded = context.limits
        unbounded.maxCompressionRatio = .max
        unbounded.ratioCheckAfterBytes = .max
        let reader = ZipPackage(
            file: package.file, index: package.index, limits: unbounded,
            budget: DecompressionBudget(limit: SourceIntegrity.budgetBytes))
        let transformer = try PartTransformer(plan: plan, package: reader, xmlLimits: context.limits, writer: writer)
        let total = package.index.raw.entries.enumerated()
            .filter { transformer.actions[$0.offset] != .delete }
            .reduce(Int64(0)) { $0 + Int64($1.element.endOffset - $1.element.localOffset) }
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
        try checkCancellation()

        // 6. On stable storage before anyone reads it back
        do throws(OutputFileError) {
            try file.synchronize()
            try file.close()
        } catch {
            throw map(error, needed: needed, folder: folder, hooks: hooks)
        }
        hooks.written(temporary.url)
        let wrote = clock.now
        try checkCancellation()

        // 6b. What happened to every planned part, and the saving of every opportunity (design 2.2, 6.2): the
        // same `Attribution` as the dry run. Only a part that was edited and also asked for by PKG-001 needs one
        // more compression: `r(orig)`, the unchanged content with our codec.
        let sourceEntries = package.index.entries
        var sourceWritten: [Int: ZipWrittenEntry] = [:]
        for entry in written.entries { sourceWritten[entry.sourceIndex] = entry }
        var parts: [PartOutcome] = []
        for change in plan.changes {
            guard let position = writer.entry(of: change.part) else { continue }
            let info = sourceEntries[position]
            let after = sourceWritten[position]
            let kind: PartOutcome.Kind =
                switch (change.action, after?.outcome) {
                case (.delete, _): .deleted
                case (.edit, _), (.editSheet, _): .edited
                case (.recompressIfSmaller, .replaced?): .recompressed
                case (.recompressIfSmaller, _): .notSmaller
                }
            parts.append(
                PartOutcome(
                    part: change.part, kind: kind, compressedBefore: info.compressedSize,
                    compressedAfter: after.map { Int64($0.compressedSize) } ?? 0,
                    uncompressedBefore: info.uncompressedSize,
                    uncompressedAfter: after.map { Int64($0.uncompressedSize) } ?? 0,
                    footprintBefore: info.footprint))
        }
        let originals = try await compressedOriginals(
            plan: plan, reader: reader, xmlLimits: context.limits, writer: writer, needed: needed, folder: folder,
            hooks: hooks)
        var sheets: [String: SheetCounts] = [:]
        for change in plan.changes {
            guard let entry = writer.entry(of: change.part) else { continue }
            sheets[change.part.asciiLowercased] = transformer.sheetCounts[entry]
        }
        let attributed = Attribution.summarize(
            plan: plan, outcomes: parts, originals: originals, sheets: sheets, sourceSize: package.file.size,
            resultSize: written.size)
        try checkCancellation()

        // 7. L1 on the temporary file; L1-8 hashes the source again
        progress.report(.validating, done: 0, total: 1)
        let result: ReadOnlyFile
        do throws(FileOpenError) {
            result = try ReadOnlyFile(url: temporary.url)
        } catch {
            if case .io(let code) = error { throw .io(errno: code) }
            throw .io(errno: POSIXErrorCode.EIO.rawValue)
        }
        var l1: L1Report
        do throws(L1ValidationError) {
            l1 = try L1Validator.validate(result: result, source: source, sourceSHA256: integrity.sha256, plan: plan)
        } catch {
            throw .cancelled
        }
        l1 = hooks.l1(l1)
        guard l1.passed else { throw .validationFailed(l1) }

        // 7a. L2 on the same open file: what the sheets changed by rule show and compute
        var l2: L2Report?
        do throws(L2Error) {
            l2 = try await L2Validator.validate(result: result, source: source, plan: plan)
        } catch {
            throw .cancelled
        }
        l2 = hooks.l2(l2)
        if let l2, !l2.passed { throw .semanticsChanged(l2) }
        progress.report(.validating, done: 1, total: 1)
        let validated = clock.now
        try checkCancellation()

        func seconds(_ from: ContinuousClock.Instant, _ to: ContinuousClock.Instant) -> Fixed1 {
            let parts = (to - from).components
            return Fixed1(rounding: Double(parts.seconds) + Double(parts.attoseconds) / 1e18)
        }
        func makeReport(committedAt end: ContinuousClock.Instant) -> ExecutionReport {
            ExecutionReport(
                target: target, selected: plan.selected, sourceSize: package.file.size, resultSize: written.size,
                sourceSHA256: integrity.sha256, parts: parts, becameZip64: written.becameZip64, l1: l1, l2: l2,
                savings: attributed.savings, overhead: attributed.overhead, codecs: Deflater.versions,
                durations: PhaseDurations(
                    verifyingSource: seconds(verifying, verified), writing: seconds(verified, wrote),
                    validating: seconds(wrote, validated), committing: seconds(validated, end)))
        }

        // 7b. Nothing to gain: no commit, the temporary file goes (`defer`)
        if request.requireSaving, !attributed.savings.isWorthWriting {
            throw .nothingToGain(makeReport(committedAt: validated))
        }

        // 8. Last checks and the commit; from here on cancellation is ignored: one rename, all or nothing
        progress.report(.committing, done: 0, total: 1)
        hooks.beforeCommit()
        guard FileIdentity(url: request.source) == sourceAtOpen else { throw .sourceChanged }
        try checkTarget(target, source: request.source, sourceAtOpen: sourceAtOpen, overwrite: overwrite)
        try temporary.commit(to: target, overwrite: overwrite)
        committed = true
        FileCommit.synchronizeFolder(folder)
        progress.report(.committing, done: 1, total: 1)
        let done = clock.now

        // 9. The report
        return makeReport(committedAt: done)
    }

    /// `r(orig)` for edited parts that PKG-001 also asked for: the compressed size of the unchanged content, by
    /// `asciiLowercased` part name (design 2.2, 6.2). Nothing else is compressed a second time.
    private static func compressedOriginals(
        plan: ExecutionPlan, reader: ZipPackage, xmlLimits: ReadLimits, writer: ZipWriter, needed: Int64,
        folder: URL, hooks: Hooks
    ) async throws(ExecutionError) -> [String: Int64] {
        let asked = plan.changes.filter(\.isMeasuredTwice).map {
            PlannedChange(part: $0.part, action: .recompressIfSmaller, contributions: [])
        }
        guard !asked.isEmpty else { return [:] }
        let measuring = ExecutionPlan(selected: [], changes: asked, scope: .none, requiredConfirmations: [])
        let transformer = try PartTransformer(plan: measuring, package: reader, xmlLimits: xmlLimits, writer: writer)
        let byEntry = PartTransformer.byEntry(asked, writer)
        var sizes: [String: Int64] = [:]
        do {
            for entry in reader.index.physicalOrder {
                guard case .replace? = transformer.actions[entry],
                    let change = byEntry[entry]
                else { continue }
                if Task.isCancelled { throw ExecutionError.cancelled }
                hooks.compressed(change.part)
                switch try await transformer.replacement(entry) {
                case .compressed(let bytes, _, let size):
                    sizes[change.part.asciiLowercased] = writer.recompressedSize(
                        of: change.part, compressed: Int64(bytes.count), uncompressed: size)
                case .stream(let produce):
                    let counter = CountingSink()
                    let summary = try produce(counter)
                    sizes[change.part.asciiLowercased] = writer.recompressedSize(
                        of: change.part, compressed: counter.bytesWritten, uncompressed: summary.uncompressedSize)
                }
            }
        } catch {
            transformer.cancelAll()
            throw map(error, needed: needed, folder: folder, hooks: hooks)
        }
        transformer.cancelAll()
        return sizes
    }
    // MARK: Gates

    /// Section 2.2 of the design, items 1–3, on the plan as it is now.
    static func gate(_ plan: ExecutionPlan, policy: FormatPolicy, granted: Set<WriteConfirmation>)
        throws(ExecutionError)
    {
        if !policy.writeBlockers.isEmpty { throw .blocked(policy.writeBlockers) }
        var changes: [OpportunityID: [PartChange]] = [:]
        for change in plan.changes {
            for contribution in change.contributions {
                changes[contribution.opportunity, default: []].append(
                    PartChange(part: change.part, action: contribution.action))
            }
        }
        for id in plan.selected {
            let needed = ChangeSet.scope(of: changes[id] ?? [])
            guard needed.rank <= policy.writeScope.rank else {
                throw .plan(.scopeNotAllowed(id, needed: needed, allowed: policy.writeScope))
            }
        }
        guard plan.scope.rank <= policy.writeScope.rank else {
            throw .plan(
                .scopeNotAllowed(
                    plan.selected.first ?? OpportunityID(rawValue: ""), needed: plan.scope,
                    allowed: policy.writeScope))
        }
        let missing = Set(plan.requiredConfirmations).union(policy.writeConfirmations).subtracting(granted)
        if !missing.isEmpty { throw .confirmationMissing(missing.sorted()) }
    }

    /// Step 2: never the source, by spelling or by file (hard and symbolic links), and only a regular file
    /// may be replaced.
    static func checkTarget(_ target: URL, source: URL, sourceAtOpen: FileIdentity, overwrite: Bool)
        throws(ExecutionError)
    {
        if target.standardizedFileURL.path == source.standardizedFileURL.path { throw .targetIsSource }
        if let identity = FileIdentity(url: target),
            identity == sourceAtOpen || identity == FileIdentity(url: source)
        {
            throw .targetIsSource
        }
        // the name itself, links not followed: a dangling link is a name too
        guard (try? FileManager.default.attributesOfItem(atPath: target.path)) != nil else { return }
        guard overwrite else { throw .targetExists }
        let resolved = target.resolvingSymlinksInPath()
        let type = (try? FileManager.default.attributesOfItem(atPath: resolved.path))?[.type] as? FileAttributeType
        guard type == .typeRegular else { throw .targetNotRegularFile }
    }

    private static func checkCancellation() throws(ExecutionError) {
        if Task.isCancelled { throw .cancelled }
    }

    // MARK: Errors

    static func map(_ error: any Error, needed: Int64, folder: URL, hooks: Hooks) -> ExecutionError {
        switch error {
        case let error as ExecutionError: return error
        case let error as OutputFileError:
            switch error {
            case .exists: return .io(errno: POSIXErrorCode.EEXIST.rawValue)
            case .io(let code) where code == POSIXErrorCode.ENOSPC.rawValue || code == POSIXErrorCode.EDQUOT.rawValue:
                let available = (try? hooks.availableSpace(folder)) ?? 0
                return .diskFull(needed: needed, available: available)
            case .io(let code): return .io(errno: code)
            }
        case let error as ZipWriterError:
            switch error {
            case .cancelled: return .cancelled
            case .sourceRead(.io(let code)): return .io(errno: code)
            case .sourceRead: return .sourceChanged
            case .invalidAction: return .unwritable(reason: "invalidAction")
            case .partTooLargeToReplace: return .unwritable(reason: "partTooLargeToReplace")
            case .localZip64FieldTruncated: return .unwritable(reason: "localZip64FieldTruncated")
            case .extraFieldTooLong: return .unwritable(reason: "extraFieldTooLong")
            case .streamNotRepeatable: return .unwritable(reason: "streamNotRepeatable")
            }
        case let error as PartReadError: return PartTransformer.map(error, part: PartName(rawValue: ""))
        case is CancellationError: return .cancelled
        default: return .io(errno: posixCode(error))
        }
    }

    static func posixCode(_ error: any Error) -> Int32 {
        let error = error as NSError
        if error.domain == NSPOSIXErrorDomain { return Int32(truncatingIfNeeded: error.code) }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError, underlying.domain == NSPOSIXErrorDomain {
            return Int32(truncatingIfNeeded: underlying.code)
        }
        if error.domain == NSCocoaErrorDomain {
            switch error.code {
            case NSFileWriteFileExistsError: return POSIXErrorCode.EEXIST.rawValue
            case NSFileNoSuchFileError, NSFileReadNoSuchFileError: return POSIXErrorCode.ENOENT.rawValue
            case NSFileWriteOutOfSpaceError: return POSIXErrorCode.ENOSPC.rawValue
            case NSFileWriteNoPermissionError, NSFileReadNoPermissionError: return POSIXErrorCode.EACCES.rawValue
            default: break
            }
        }
        return POSIXErrorCode.EIO.rawValue
    }
}

/// At most ten reports a second.
struct Throttle {
    let clock: ContinuousClock
    private var last: ContinuousClock.Instant?

    init(clock: ContinuousClock) {
        self.clock = clock
    }

    mutating func due() -> Bool {
        let now = clock.now
        if let last, now - last < .milliseconds(100) { return false }
        last = now
        return true
    }
}

/// Where the result is written before the commit, and how it gets to the target.
struct TemporaryFile {
    let url: URL
    /// The App's item replacement folder, removed after the commit.
    let folder: URL?

    static func make(for destination: OutputDestination) throws(ExecutionError) -> TemporaryFile {
        let target = destination.target
        let unique = "xlopt-\(UUID().uuidString).tmp"
        switch destination {
        case .sibling:
            // a recognizable name: a crash leaves it, the CLI removes it on a second SIGINT
            let name = ".\(target.lastPathComponent).\(unique)"
            return TemporaryFile(url: target.deletingLastPathComponent().appending(path: name), folder: nil)
        case .replacementDirectory:
            #if !canImport(Darwin)
                // the App is macOS only; elsewhere the folder of the target is on its volume for certain
                let name = ".\(target.lastPathComponent).\(unique)"
                return TemporaryFile(url: target.deletingLastPathComponent().appending(path: name), folder: nil)
            #endif
            let folder: URL
            do {
                folder = try FileManager.default.url(
                    for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: target, create: true)
            } catch {
                throw .replacementDirectoryUnavailable
            }
            return TemporaryFile(url: folder.appending(path: "\(target.lastPathComponent).\(unique)"), folder: folder)
        }
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
        removeFolder()
    }

    func removeFolder() {
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    /// Atomic (`FileCommit`, POSIX): the target is the old file or the whole result, never a part of it.
    /// An existing target is replaced by `rename(2)` (only with `overwrite`); a new name is taken exclusively,
    /// so a file that appeared after the check is never replaced without `overwrite`.
    func commit(to target: URL, overwrite: Bool) throws(ExecutionError) {
        let exists = (try? FileManager.default.attributesOfItem(atPath: target.path)) != nil
        if exists, !overwrite { throw .targetExists }
        var outcome: OutputFileError?
        if !exists {
            do throws(OutputFileError) {
                try FileCommit.moveExclusive(url, to: target)
                return
            } catch {
                outcome = error
            }
            // the name appeared after the check: replaced only with `overwrite`
            guard outcome == .exists, overwrite else { throw map(outcome) }
        }
        do throws(OutputFileError) {
            try FileCommit.replace(target, with: url)
        } catch {
            throw map(error)
        }
    }

    private func map(_ error: OutputFileError?) -> ExecutionError {
        Self.map(error, replacementDirectory: folder != nil)
    }

    /// `EXDEV` from the App's temporary folder: it is on another volume than the target, so the user is asked to
    /// choose a folder on this Mac (design 2.7, C-3). Not `ENOTSUP`: exFAT is handled by `FileCommit`. The CLI
    /// (`.sibling`) keeps the plain errno.
    static func map(_ error: OutputFileError?, replacementDirectory: Bool) -> ExecutionError {
        switch error {
        case .exists?: .targetExists
        case .io(let code)? where replacementDirectory && code == POSIXErrorCode.EXDEV.rawValue:
            .replacementDirectoryUnavailable
        case .io(let code)?: .io(errno: code)
        case nil: .io(errno: POSIXErrorCode.EIO.rawValue)
        }
    }
}
