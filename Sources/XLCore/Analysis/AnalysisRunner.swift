import Foundation

public enum AnalysisEvent: Sendable {
    case preflightFinished(DisplayVerdict)
    case moduleStarted(ModuleID)
    case moduleFinished(ModuleID, ModuleStatus)
}

/// What one run gives: the model of the workbook and the facts about the file it was read from.
public struct AnalysisResult: Sendable {
    public let snapshot: WorkbookSnapshot
    public let file: FileFacts
    /// The opened package the analysis read, for `OptimizationSession` (design 2.7, C-1): the same descriptor, so
    /// the SHA-256 in `file` is of the file the optimizers will see. In memory only, not `Codable`; nil when the
    /// file was rejected before a package was opened.
    public let preflight: PreflightResult?

    public init(snapshot: WorkbookSnapshot, file: FileFacts, preflight: PreflightResult? = nil) {
        self.snapshot = snapshot
        self.file = file
        self.preflight = preflight
    }
}

/// Preflight, then every analyzer in a task group (design 1.5 §5).
public struct AnalysisRunner: Sendable {
    private let analyzers: [any Analyzer]
    private let limits: ReadLimits
    private let log: any CoreLog

    public init(analyzers: [any Analyzer], limits: ReadLimits, log: any CoreLog) {
        self.analyzers = analyzers
        self.limits = limits
        self.log = log
    }

    /// Throws only `CancellationError`; a failure of a module becomes `ModuleStatus.failed` and a finding.
    /// No partial snapshot is returned.
    public func run(
        _ file: URL, progress: (@Sendable (AnalysisEvent) -> Void)? = nil
    ) async throws -> AnalysisResult {
        try Task.checkCancellation()
        let handle: ReadOnlyFile?
        let gate: PreflightResult
        do throws(FileOpenError) {
            let opened = try ReadOnlyFile(url: file)
            handle = opened
            gate = preflight(opened, fileExtension: file.pathExtension, limits: limits, log: log)
        } catch {
            handle = nil
            gate = rejected(error, log: log)
        }
        try Task.checkCancellation()
        progress?(.preflightFinished(gate.policy.displayVerdict))
        // the same descriptor as Preflight and the analyzers: the hash is of the file they read
        let facts = try FileFacts.read(handle, url: file)
        let modules = try await analyze(gate, progress: progress)
        // an analyzer that does not look at cancellation must not turn a cancelled run into a report
        try Task.checkCancellation()
        let snapshot = WorkbookSnapshot(
            format: gate.format, policy: gate.policy, preflightFindings: gate.findings, modules: modules)
        return AnalysisResult(snapshot: snapshot, file: facts, preflight: handle == nil ? nil : gate)
    }

    private func analyze(
        _ gate: PreflightResult, progress: (@Sendable (AnalysisEvent) -> Void)?
    ) async throws -> [ModuleResult] {
        guard gate.policy.canAnalyze, let context = gate.context, let package = gate.package else { return [] }
        let (kept, duplicates) = Self.unique(analyzers)
        for id in duplicates {
            assertionFailure("Two analyzers with the id \(id.rawValue)")
            log.warning("analyzer \(id.rawValue) is listed twice; the second one is skipped")
        }
        return try await withThrowingTaskGroup(of: ModuleResult.self) { group in
            for analyzer in kept {
                group.addTask {
                    progress?(.moduleStarted(analyzer.id))
                    let result = try await Self.module(analyzer, package: package, context: context)
                    progress?(.moduleFinished(result.module, result.status))
                    return result
                }
            }
            var results: [ModuleResult] = []
            for try await result in group { results.append(result) }
            return results
        }
    }

    /// The first analyzer of every id, and the ids that came again.
    static func unique(_ analyzers: [any Analyzer]) -> (kept: [any Analyzer], duplicates: [ModuleID]) {
        var seen: Set<ModuleID> = []
        var kept: [any Analyzer] = []
        var duplicates: [ModuleID] = []
        for analyzer in analyzers {
            if seen.insert(analyzer.id).inserted {
                kept.append(analyzer)
            } else {
                duplicates.append(analyzer.id)
            }
        }
        return (kept, duplicates)
    }

    /// Opens `any Analyzer` and erases the type of its report.
    private static func module<A: Analyzer>(
        _ analyzer: A, package: any ReadOnlyPackage, context: AnalysisContext
    ) async throws -> ModuleResult {
        do {
            try Task.checkCancellation()
            let output = try await analyzer.analyze(package, context: context)
            return ModuleResult(
                module: analyzer.id, schemaVersion: A.Report.schemaVersion, status: .completed,
                report: output.report, findings: output.findings)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            // the type name only: a description of the error may quote the file
            let type = String(describing: Swift.type(of: error))
            let finding = Finding(
                code: FindingCode(module: analyzer.id, name: "moduleFailed"), severity: .error,
                message: LocalizedText(
                    key: "finding.moduleFailed", arguments: [.literal(analyzer.id.rawValue), .literal(type)]))
            return ModuleResult(
                module: analyzer.id, schemaVersion: A.Report.schemaVersion,
                status: .failed(LocalizedText(key: "module.status.failed", arguments: [.literal(type)])),
                report: nil, findings: [finding])
        }
    }
}
