import Foundation

// The first write of a repair or an adaptation (ADR-0015, design 7.1 §2): the workbook of the person → the corrected
// temporary file. The third entry of `Executor`, on the same steps (`WritePipeline`): checkboxes → target ≠ source →
// space → SourceIntegrity → places of the fixes → temporary file → writer → L1 → L2 of content → diagnosis → source
// checked again → commit. The corrected file is whole and free of known causes, or there is none.

/// L2 of corrected content: the copy differs from the source in what the fixes say, and in nothing else. It is given
/// the fixes as they were shown, not the plan or the patches made of them.
protocol ContentChecking: Sendable {
    /// `result` is open and has passed L1. Everything that cannot be ruled out is a failure of the report.
    func check(
        result: ReadOnlyFile, source: PreflightResult, mode: ContentMode, fixes: [ContentFix]
    ) async throws(L2Error) -> ContentL2Report
}

/// The real one: `ContentL2`.
struct ContentComparison: ContentChecking {
    func check(
        result: ReadOnlyFile, source: PreflightResult, mode: ContentMode, fixes: [ContentFix]
    ) async throws(L2Error) -> ContentL2Report {
        guard let package = source.package as? ZipPackage, let context = source.context else {
            return ContentL2Report(checkedParts: 0, differences: 0, failures: [ContentL2Failure(reason: .unreadable)])
        }
        do throws(CancellationError) {
            return try await ContentL2.check(fixes, source: package, copy: result, limits: context.limits)
        } catch {
            throw .cancelled
        }
    }
}

package struct ContentExecution: ContentWriting {
    private let check: any ContentChecking

    package init() { self.init(check: ContentComparison()) }

    init(check: any ContentChecking) {
        self.check = check
    }

    package func write(
        _ request: ContentWriteRequest, source: PreflightResult, progress: any ExecutionProgress
    ) async throws(ContentError) -> CorrectedFile {
        try await Executor.applyContent(
            request, source: source, check: check, progress: progress, hooks: Executor.Hooks())
    }
}

extension Executor {
    static func applyContent(
        _ request: ContentWriteRequest, source: PreflightResult, check: any ContentChecking,
        progress: some ExecutionProgress, hooks: Hooks
    ) async throws(ContentError) -> CorrectedFile {
        do {
            return try await writeContent(
                request, source: source, check: check, progress: progress, hooks: hooks)
        } catch let error as ContentError {
            throw error
        } catch let error as ExecutionError {
            throw ContentError(error)
        } catch is CancellationError {
            throw .cancelled
        } catch {
            throw .execution(.io(errno: posixCode(error)))
        }
    }

    private static func writeContent(
        _ request: ContentWriteRequest, source: PreflightResult, check: any ContentChecking,
        progress: some ExecutionProgress, hooks: Hooks
    ) async throws -> CorrectedFile {
        // 1. Gates, again: what the source allows, then what the person answered to the list that was shown
        _ = try ContentPlanner(source)
        let plan = request.plan
        guard !plan.parts.isEmpty, plan.fixes == request.proposal.fixes.map(\.id) else {
            throw ContentError.nothingToFix
        }
        try ContentPlanner.authorize(plan, accepted: request.accepted, granted: request.granted)
        guard let package = source.package as? ZipPackage, let context = source.context else {
            throw ExecutionError.sourceNotWritable
        }
        // L1 proves the removal of one chain; a workbook has no second one
        guard plan.removedParts.count <= 1 else { throw ExecutionError.unwritable(reason: "calculationChains") }

        // 2, 3. As for a rewrite: new content compressed by us may take more than it did
        let pipeline = try WritePipeline(
            source: source, package: package, limits: context.limits, sourceURL: request.source,
            destination: .sibling(request.file, overwrite: false),
            needed: rewriteSpace(sourceSize: package.file.size), hooks: hooks)
        try pipeline.checkSpace()
        try checkCancellation()
        let integrity = try pipeline.verifySource(known: nil, progress: progress)
        try checkCancellation()

        // the places, before there is a file: a fix that does not fit the source is named
        let tools = pipeline.makeTools()
        let cuts = try ContentCutter.locate(plan, in: tools.reader, limits: context.limits)
        try checkCancellation()

        // 4–6. The temporary file, the writer, stable storage
        let copy = try PendingCopy(for: pipeline.destination, progress: progress)
        defer { copy.close() }
        let file = try pipeline.createFile(copy)
        let transformer = try PartTransformer(
            content: cuts, package: tools.reader, xmlLimits: context.limits, writer: tools.writer,
            bufferLimit: hooks.bufferLimit)
        let written = try await pipeline.write(transformer, with: tools.writer, to: file, copy, progress: progress)
        try checkCancellation()

        // 7. L1, L2, the diagnosis: on one open file
        progress.report(.validating, done: 0, total: 3)
        let result = try pipeline.openResult(copy)
        let l1 = try pipeline.proveL1 { () throws(L1ValidationError) in
            try L1Validator.validate(
                result: result, source: source, sourceSHA256: integrity.sha256,
                content: ContentL1Plan(edited: Set(plan.parts.map(\.part)), calculationChain: plan.removedParts.first))
        }
        progress.report(.validating, done: 1, total: 3)
        try checkCancellation()
        // both only read; if both refuse, L2 is the one that is named
        let opened = pipeline.open(result, log: context.log)
        async let diagnosis = opened.package == nil ? [] : request.audit.audit(opened)
        let l2: ContentL2Report
        do throws(L2Error) {
            l2 = try await check.check(
                result: result, source: source, mode: request.mode, fixes: request.proposal.fixes)
        } catch {
            throw ContentError.cancelled
        }
        try checkCancellation()
        guard l2.passed else { throw ContentError.contentCheckFailed(l2) }
        progress.report(.validating, done: 2, total: 3)
        try pipeline.judge(opened, await diagnosis)
        // the second write starts from these very bytes
        guard let sha256 = try FileFacts.read(result, url: copy.url).sha256 else {
            throw ExecutionError.io(errno: POSIXErrorCode.EIO.rawValue)
        }
        progress.report(.validating, done: 3, total: 3)
        try checkCancellation()

        // 8. The source once more and the commit
        _ = try pipeline.commit(copy, result: result, protection: .closed, progress: progress)
        return CorrectedFile(
            size: written.size, sha256: sha256,
            origin: SourceOrigin(url: request.source, identity: pipeline.sourceAtOpen, sha256: integrity.sha256),
            opened: opened, l1: l1, l2: l2)
    }
}

extension ContentError {
    /// What stopped a write, in the words of a repair.
    init(_ error: ExecutionError) {
        switch error {
        case .cancelled: self = .cancelled
        case .confirmationMissing(let missing): self = .confirmationMissing(missing)
        case .auditFailed(let failures): self = .auditFailed(failures.map(\.resultAudit))
        default: self = .execution(error)
        }
    }
}
