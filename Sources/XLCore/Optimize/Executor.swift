import Foundation

// Execution (F-09; design 2.2, section 4; ADR-0010): the only code that writes a workbook (rule 4 of CLAUDE.md).
// Gates → target ≠ source → free space → SourceIntegrity → temporary file → writer → fsync → L1 → L2 of the
// sheets changed by rule → source and target checked again → atomic commit. The source is only read (НФТ-1); the result exists whole or not at all
// (НФТ-2): the temporary file is removed on every way out but the commit. The steps that do not depend on what is
// written are in `WritePipeline`; here is what optimization adds: the plan, L2, the saving.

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
    /// The second write of a repair: `source` is the corrected temporary file, this is the workbook the person
    /// opened. The target is compared with it too, and it must not have changed until the commit.
    public let origin: SourceOrigin?
    /// Asked about the finished file after L1 and L2; what it finds ends the run with `auditFailed`.
    public let audit: (any ResultAudit)?

    public init(
        plan: ExecutionPlan, granted: Set<WriteConfirmation>, destination: OutputDestination, source: URL,
        requireSaving: Bool = false, origin: SourceOrigin? = nil, audit: (any ResultAudit)? = nil
    ) {
        self.plan = plan
        self.granted = granted
        self.destination = destination
        self.source = source
        self.requireSaving = requireSaving
        self.origin = origin
        self.audit = audit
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
    /// The rewriter's checks of the result found something (residue), or `ExecutionRequest.audit` did (then
    /// `resultAudit` of each gives its words back): nothing is committed.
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
        try await execute(
            request, source: source, integrity: integrity, originals: [:], progress: progress, hooks: Hooks())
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
        /// `r(orig)` begins to be compressed (tests: only when the write is over).
        var measuring: () -> Void = {}
        /// Parts above it are streamed; tests lower it to stream small ones.
        var bufferLimit = Deflater.bufferLimit
    }

    static func execute(
        _ request: ExecutionRequest, source: PreflightResult, integrity known: SourceIntegrityReport?,
        originals knownOriginals: [String: PartFigure] = [:], progress: some ExecutionProgress, hooks: Hooks
    ) async throws(ExecutionError) -> ExecutionReport {
        guard let package = source.package as? ZipPackage, let context = source.context else {
            throw .sourceNotWritable
        }
        let plan = request.plan

        // 1. Gates, again: the plan may have been made before the user answered
        try gate(plan, policy: source.policy, granted: request.granted)
        if let known, !known.writeBlockers.isEmpty { throw .blocked(known.writeBlockers) }

        // 2, 3. Target ≠ source, space on the target's volume
        let pipeline = try WritePipeline(
            source: source, package: package, limits: context.limits, sourceURL: request.source,
            destination: request.destination, needed: package.file.size + spareBytes, origin: request.origin,
            hooks: hooks)
        try pipeline.checkSpace()
        try checkCancellation()

        // SourceIntegrity: CRC of every part and SHA-256, unless it ran after analysis
        let clock = ContinuousClock()
        let verifying = clock.now
        let integrity = try pipeline.verifySource(known: known, progress: progress)
        if known != nil { try pipeline.verifyCorrected(integrity) }
        let verified = clock.now
        try checkCancellation()

        // 4. The temporary file
        let copy = try PendingCopy(for: request.destination, progress: progress)
        defer { copy.close() }
        let file = try pipeline.createFile(copy)

        // 5, 6. The writer, with the compression window ahead of it; then on stable storage
        let tools = pipeline.makeTools()
        let transformer = try PartTransformer(
            plan: plan, package: tools.reader, xmlLimits: context.limits, writer: tools.writer,
            known: knownOriginals, bufferLimit: hooks.bufferLimit)
        let written = try await pipeline.write(transformer, with: tools.writer, to: file, copy, progress: progress)
        let wrote = clock.now
        try checkCancellation()

        // `r(orig)`, only for the report: beside the checks, which wait for nothing of it. Not beside the write: that
        // keeps several large parts in memory already, and one more adds up to 190 MB to the peak.
        hooks.measuring()
        let originals = OriginalSizes(
            plan: plan, known: knownOriginals, package: package, readLimits: tools.unbounded,
            xmlLimits: context.limits, writer: tools.writer, bufferLimit: hooks.bufferLimit)
        defer { originals.cancel() }

        // 6b. What happened to every planned part
        let sourceEntries = package.index.entries
        var sourceWritten: [Int: ZipWrittenEntry] = [:]
        for entry in written.entries { sourceWritten[entry.sourceIndex] = entry }
        var parts: [PartOutcome] = []
        for change in plan.changes {
            guard let position = tools.writer.entry(of: change.part) else { continue }
            let info = sourceEntries[position]
            let after = sourceWritten[position]
            let kind: PartOutcome.Kind =
                switch (change.action, after?.outcome) {
                case (.delete, _): .deleted
                case (.edit, _), (.editSheet, _), (.editFormulas, _), (.editStyles, _): .edited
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
        var sheets: [String: SheetCounts] = [:]
        var formulas: [String: FormulaPartTally] = [:]
        var styles: [String: StyleSheetTally] = [:]
        for change in plan.changes {
            guard let entry = tools.writer.entry(of: change.part) else { continue }
            sheets[change.part.asciiLowercased] = transformer.sheetCounts[entry]
            formulas[change.part.asciiLowercased] = transformer.formulaTallies[entry]
            styles[change.part.asciiLowercased] = transformer.styleTallies[entry]
        }

        // 7. L1 on the temporary file; L1-8 hashes the source again
        progress.report(.validating, done: 0, total: 1)
        let result = try pipeline.openResult(copy)
        let l1 = try pipeline.proveL1 { () throws(L1ValidationError) in
            try L1Validator.validate(result: result, source: source, sourceSHA256: integrity.sha256, plan: plan)
        }

        // 7a. L2 on the same open file: what the sheets changed by rule show and compute
        var l2: L2Report?
        do throws(L2Error) {
            l2 = try await L2Validator.validate(result: result, source: source, plan: plan)
        } catch {
            throw .cancelled
        }
        l2 = hooks.l2(l2)
        if let l2, !l2.passed { throw .semanticsChanged(l2) }
        if let audit = request.audit {
            try checkCancellation()
            try await pipeline.prove(by: audit, result: result, log: context.log)
        }
        let validated = clock.now
        try checkCancellation()

        // 7b. The saving of every opportunity (design 2.2, 6.2): the same `Attribution` as the dry run. Only a part
        // that was edited and also asked for by PKG-001 needs one more compression: `r(orig)`, the unchanged
        // content with our codec. Usually it is there by now.
        let attributed = Attribution.summarize(
            plan: plan, outcomes: parts, originals: try await originals.sizes(), sheets: sheets,
            formulas: formulas, styles: styles, sourceSize: package.file.size, resultSize: written.size)
        for part in originals.compressed { hooks.compressed(part) }
        progress.report(.validating, done: 1, total: 1)
        let accounted = clock.now
        try checkCancellation()

        func makeReport(
            committedAt end: ContinuousClock.Instant, protectionLosses: [ProtectionLoss] = []
        ) -> ExecutionReport {
            ExecutionReport(
                target: pipeline.target, selected: plan.selected, sourceSize: package.file.size,
                resultSize: written.size,
                sourceSHA256: integrity.sha256, parts: parts, becameZip64: written.becameZip64, l1: l1, l2: l2,
                savings: attributed.savings, overhead: attributed.overhead, codecs: Deflater.versions,
                durations: PhaseDurations(
                    verifyingSource: WritePipeline.seconds(verifying, verified),
                    writing: WritePipeline.seconds(verified, wrote),
                    validating: WritePipeline.seconds(wrote, validated),
                    accounting: WritePipeline.seconds(validated, accounted),
                    committing: WritePipeline.seconds(accounted, end)),
                protectionLosses: protectionLosses)
        }

        // 7c. Nothing to gain: no commit, the temporary file goes (`defer`)
        if request.requireSaving, !attributed.savings.isWorthWriting {
            throw .nothingToGain(makeReport(committedAt: accounted))
        }

        // 7d. The workbook the person opened is still the one that was corrected
        let originFile = try pipeline.verifyOrigin()
        try checkCancellation()

        // 8. Last checks and the commit; from here on cancellation is ignored: one rename, all or nothing
        let protectionLosses = try pipeline.commit(
            copy, result: result, protection: originFile.map { .of($0) } ?? .source, progress: progress)
        let done = clock.now

        // 9. The report
        return makeReport(committedAt: done, protectionLosses: protectionLosses)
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
}
