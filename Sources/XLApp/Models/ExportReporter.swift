import Foundation
import XLCore
import XLModules
import XLPackage
import XLReport

/// The two formats of U-03.
public enum ExportKind: Sendable, CaseIterable {
    case markdown, json

    public var fileExtension: String {
        switch self {
        case .markdown: "md"
        case .json: "json"
        }
    }

    /// Every extension a save panel of this format lets a file name end with, lower case.
    var panelExtensions: Set<String> {
        switch self {
        case .markdown: ["md", "markdown", "mdown", "markdn", "mdwn", "mkd", "mkdn", "mdtext", "mdtxt"]
        case .json: ["json"]
        }
    }
}

/// What is kept of the analyzed file for the export: which file on the disk it is, links followed, and the
/// extension of its real name. No URL (design 1.7, У-11).
public struct SourceMark: Sendable, Equatable {
    let identity: FileIdentity?
    let realExtension: String
    /// The extension of the optimized copy: that of the real file; when the real file has none (a link with an
    /// extension to a file without one), the one the user opened it by. The one rule for `CopyTarget` and the
    /// model (review 0.2, M-18).
    let copyExtension: String
    /// A report about the file is for no one else.
    let readers: FileReaders

    /// Taken while the access to `file` is open.
    init(_ file: URL) {
        identity = FileIdentity(url: file)
        readers = FileReaders(path: file.path) ?? .owner
        let real = file.resolvingSymlinksInPath().pathExtension.lowercased()
        realExtension = real
        copyExtension = real.isEmpty ? file.pathExtension.lowercased() : real
    }

    /// Whether `target` leads to the analyzed file: by the same name, a link or a hard link.
    func isSameFile(as target: URL) -> Bool {
        guard let identity, let other = FileIdentity(url: target) else { return false }
        return other == identity
    }
}

/// A report ready to be saved: the bytes are made before the panel opens.
public struct ReportFile: Sendable {
    public let kind: ExportKind
    public let data: Data
    public let defaultName: String
    let source: SourceMark?
    /// The optimized copy the report tells about: the report may not replace it either.
    var copy: SourceMark? = nil
    /// What the save panel says before the file is written.
    var warning: UIKey? = nil
}

public enum ExportError: Error, Equatable {
    case noReport
    /// The analyzed file has an extension of the format, so the panel could name it (НФТ-1).
    case sourceExtension
    /// The chosen target leads to the analyzed file, or to a file of another kind behind a link (НФТ-1).
    case protectedTarget
}

/// The only write of the app (design 1.7 §2): whole or not at all, never into the analyzed file.
enum ReportWriter {
    static func write(_ report: ReportFile, to target: URL) throws {
        let realExtension = target.resolvingSymlinksInPath().pathExtension.lowercased()
        guard report.source?.isSameFile(as: target) != true, report.copy?.isSameFile(as: target) != true,
            report.kind.panelExtensions.contains(realExtension)
        else { throw ExportError.protectedTarget }
        try save(report.data, to: target, for: [report.source, report.copy].compactMap { $0?.readers })
    }

    /// Whole or not at all, and no more open than `books` and the file it replaces. The report is closed until it has
    /// its permissions, so it is made in the folder the system gives for it, as the copy is.
    static func save(_ data: Data, to target: URL, for books: [FileReaders]) throws {
        // the file behind a link is replaced, not the link
        let target = target.resolvingSymlinksInPath()
        let readers = books + [FileReaders(path: target.path)].compactMap { $0 }
        do {
            let folder = try FileManager.default.url(
                for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: target, create: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let file = try OutputFile(creating: folder.appending(path: "report.tmp"))
            try data.withUnsafeBytes { try file.write($0) }
            file.limitReaders(to: readers)
            try file.close()
            try FileCommit.replace(target, with: file.url)
        } catch {
            // a volume without such a folder, or a real failure: Foundation knows more ways and has words for the alert
            try data.write(to: target, options: .atomic)
            FileProtection.limit(target, to: readers)
        }
    }

    /// The same write off the main actor: the links and the file identity are asked of a disk that may have hung.
    /// A cancelled task gets `CancellationError` and the write may still end on its own.
    static func writeOffMain(_ report: ReportFile, to target: URL) async throws {
        let outcome = await OffMain.run { Result { try write(report, to: target) } }
        guard let outcome else { throw CancellationError() }
        try outcome.get()
    }

    /// The words of the alert.
    static func failureText(_ error: any Error, localizer: Localizer) -> String {
        let reason =
            switch error as? ExportError {
            case .sourceExtension: localizer.string(UIKey.exportSourceExtension.rawValue)
            case .protectedTarget: localizer.string(UIKey.exportProtectedTarget.rawValue)
            case .noReport, nil: error.localizedDescription
            }
        return localizer.string(UIKey.exportFailed.rawValue, [.literal(reason)])
    }
}

/// The export of U-03 (design 1.7 §2): the same report as `xlopt analyze` writes, the same bytes for the same key.
enum ReportExporter {
    /// The longest file name of APFS and HFS+, in bytes of UTF-8.
    private static let nameLimit = 255

    /// The default `redaction` is a new random key on every call: the hashes of two exports can't be matched.
    static func file(
        _ result: AnalysisResult, as kind: ExportKind, language: ReportLanguage, source mark: SourceMark? = nil,
        redaction: Redaction = .random(profile: .userJSON)
    ) throws -> ReportFile {
        let source = result.file.name.value
        // the panel ends the name with an extension of the format, so such a source could be chosen in it; a
        // source opened through a link counts by the name of the real file too
        let extensions = [(source as NSString).pathExtension.lowercased(), mark?.realExtension]
        guard !extensions.contains(where: { $0.map(kind.panelExtensions.contains) ?? false }) else {
            throw ExportError.sourceExtension
        }
        let report = AnalysisReport(
            snapshot: result.snapshot, file: result.file, profile: .userJSON, corpusKeyID: nil,
            xloptVersion: xloptVersion)
        let data: Data
        switch kind {
        case .markdown:
            let renderer = MarkdownRenderer(language: language, sections: ReportSections.release01)
            data = Data(renderer.render(report, redaction: redaction).utf8)
        case .json:
            data = try ReportExport.encode(report, redaction: redaction, topics: ProblemCatalog.topics)
        }
        return ReportFile(kind: kind, data: data, defaultName: defaultName(for: source, kind), source: mark)
    }

    /// `<name without extension>.report.md|json`, not hidden and not too long for the disk.
    static func defaultName(for source: String, _ kind: ExportKind) -> String {
        let suffix = ".report." + kind.fileExtension
        var stem = String((source as NSString).deletingPathExtension.drop { $0 == "." })
        while stem.utf8.count > nameLimit - suffix.utf8.count { stem.removeLast() }
        return stem.isEmpty ? "report." + kind.fileExtension : stem + suffix
    }
}

extension AnalysisSession {
    /// The report on the screen as a file, with a new key each call.
    public func export(_ kind: ExportKind) throws -> ReportFile { try exporting(kind)() }

    /// The same as work for another thread: the report of a big workbook takes seconds.
    func exporting(_ kind: ExportKind) throws -> @Sendable () throws -> ReportFile {
        guard case .report(let result) = state else { throw ExportError.noReport }
        let (language, source) = (language, source)
        return { try ReportExporter.file(result, as: kind, language: language, source: source) }
    }
}

// MARK: - the report of the optimization (design 3.2, section 7)

/// What the result on the screen was made of.
private struct OptimizationRun: Sendable {
    let report: ExecutionReport
    let outcome: OptimizationOutcome
}

extension ReportExporter {
    /// The model `xlopt optimize --report` writes, made of what the App holds after the write: the same figures,
    /// the same findings, the same bytes but for the keys of the hashes.
    static func optimizationReport(
        _ executed: ExecutionReport, outcome: OptimizationOutcome, preflight: PreflightResult,
        proposal: PlanProposal, reasons: [Finding], counts: [OpportunityID: [OptimizationCount]]
    ) -> OptimizationReport {
        let book = bookSummary(of: Set(executed.selected), proposal: proposal, preflight: preflight)
        let written = outcome == .written
        let selection = Set(executed.selected)
        let savings = Dictionary(executed.savings.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let entries = proposal.opportunities.map { opportunity in
            let saving = savings[opportunity.id]
            return OptimizationEntry(
                id: opportunity.id, risk: opportunity.risk, confirmations: opportunity.confirmations,
                selected: selection.contains(opportunity.id), heuristic: opportunity.heuristic(with: selection),
                estimate: written ? nil : saving?.bytes, actual: written ? saving?.bytes : nil,
                verdict: saving.map { verdict($0.verdict) },
                counts: counts[opportunity.id].map {
                    OptimizationCounts.adjusted($0, of: opportunity, among: proposal.opportunities, selection)
                })
        }
        let required = proposal.requiredConfirmations(for: selection)
        return OptimizationReport(
            xloptVersion: xloptVersion, outcome: outcome, format: preflight.format,
            policy: OptimizationPolicyEntry(
                verdict: preflight.policy.displayVerdict, writeScope: preflight.policy.writeScope,
                writeBlockers: preflight.policy.writeBlockers, confirmationsRequired: required,
                confirmationsGranted: required),
            selected: executed.selected, opportunities: entries,
            sizes: OptimizationSizes(
                before: executed.sourceSize, after: written ? executed.resultSize : nil,
                overhead: written ? executed.overhead : nil),
            sourceSHA256: executed.sourceSHA256, l1: written ? OptimizationL1(executed.l1) : nil,
            codecs: written ? executed.codecs : nil, parts: executed.parts,
            findings: OptimizationCounts.findings(
                preflight.findings + proposal.findings + reasons, selected: selection, of: proposal.opportunities),
            l2: written ? executed.l2.map(OptimizationL2.init) : nil, book: book)
    }

    /// What became of the names and links, as `xlopt optimize` counts it: the same plan, and the waiting links by
    /// their parts in the source.
    private static func bookSummary(
        of selection: Set<OpportunityID>, proposal: PlanProposal, preflight: PreflightResult
    ) -> OptimizationBook? {
        guard let planner = try? Planner(policy: preflight.policy, opportunities: proposal.opportunities),
            let outcome = try? planner.plan(selection: selection).book
        else { return nil }
        var waiting: WaitingLinks?
        if !outcome.waitingLinks.isEmpty, let context = preflight.context,
            let basis = proposal.opportunities.lazy.compactMap({ $0.changeSet.book?.basis }).first
        {
            let bytes = outcome.waitingLinks.reduce(Int64(0)) { sum, number in
                let part = basis.links[Int(number) - 1].part
                return sum + (context.index.entry(for: part)?.footprint ?? 0)
                    + (context.index.entry(for: part.relationshipsPart)?.footprint ?? 0)
            }
            waiting = WaitingLinks(count: outcome.waitingLinks.count, bytes: bytes)
        }
        return OptimizationBook(outcome, waiting: waiting)
    }

    private static func verdict(_ verdict: SavingVerdict) -> OptimizationEntry.Verdict {
        switch verdict {
        case .saves: .saves
        case .nothingToGain: .nothingToGain
        case .applies: .applies
        case .waits: .waits
        }
    }

    static func optimizationFile(
        _ report: OptimizationReport, of source: String, as kind: ExportKind, language: ReportLanguage,
        redaction: Redaction = .random(profile: .userJSON)
    ) throws -> ReportFile {
        try resultFile(report, of: source, as: kind, suffix: .optimizeExportFileSuffix, language, redaction) {
            OptimizationRenderer(language: language).render(report, redaction: redaction)
        }
    }

    /// The report of a repaired workbook: the fixes and the operations.
    static func repairFile(
        _ report: ContentRepairReport, of source: String, as kind: ExportKind, language: ReportLanguage,
        redaction: Redaction = .random(profile: .userJSON)
    ) throws -> ReportFile {
        try resultFile(report, of: source, as: kind, suffix: .optimizeExportRepairSuffix, language, redaction) {
            ContentRepairRenderer(language: language).render(report, redaction: redaction)
        }
    }

    private static func resultFile(
        _ report: some Encodable, of source: String, as kind: ExportKind, suffix: UIKey, _ language: ReportLanguage,
        _ redaction: Redaction, markdown: () -> String
    ) throws -> ReportFile {
        guard !kind.panelExtensions.contains((source as NSString).pathExtension.lowercased()) else {
            throw ExportError.sourceExtension
        }
        let data: Data
        switch kind {
        case .markdown: data = Data(markdown().utf8)
        case .json: data = try ReportExport.document(report, redaction: redaction, topics: ProblemCatalog.topics)
        }
        let suffix = " (" + Localizer(language: language).string(suffix.rawValue) + ")"
        return ReportFile(
            kind: kind, data: data, defaultName: defaultName(for: source, kind, suffix: suffix), source: nil)
    }

    /// `<name without extension> (optimization report).md|json`, not hidden and not too long for the disk.
    static func defaultName(for source: String, _ kind: ExportKind, suffix: String) -> String {
        let ending = suffix + "." + kind.fileExtension
        var stem = String((source as NSString).deletingPathExtension.drop { $0 == "." || $0 == " " })
        while !stem.isEmpty, (stem + ending).utf8.count > nameLimit { stem.removeLast() }
        return stem.isEmpty ? String(ending.drop { $0 == " " }) : stem + ending
    }
}

extension AnalysisSession {
    /// Whether a result of an optimization is on the screen: there is a report of it to save.
    var hasOptimizationReport: Bool { optimizationRun != nil }

    /// That of a repaired workbook says more: it is also about the fixes.
    var optimizationReportWarning: UIKey { repair == nil ? .optimizeExportWarning : .optimizeExportRepairWarning }

    private var optimizationRun: OptimizationRun? {
        switch optimization?.phase {
        case .result(let report): OptimizationRun(report: report, outcome: .written)
        case .nothingToOptimize(let report) where repair == nil:
            OptimizationRun(report: report, outcome: .nothingToOptimize)
        default: nil
        }
    }

    /// The report of the result on the screen as a file, with a new key each call. It holds the names of the
    /// sheets and the SHA-256 of the book. Of a repaired workbook: from the file the person opened, with the fixes.
    public func exportOptimization(_ kind: ExportKind) throws -> ReportFile { try exportingOptimization(kind)() }

    /// The same as work for another thread: half a million fixes are seconds.
    func exportingOptimization(_ kind: ExportKind) throws -> @Sendable () throws -> ReportFile {
        guard case .report(let result) = state, let model = optimization,
            let preflight = repair == nil ? result.preflight : repairedPreflight, let proposal = model.proposal,
            let run = optimizationRun
        else { throw ExportError.noReport }
        var repaired: ContentReport?
        if let repair {
            guard case .repaired(_, let report) = repair.state else { throw ExportError.noReport }
            repaired = report
        }
        let (reasons, counts, name, language) = (model.reasons, model.counts, result.file.name.value, language)
        let (source, warning, fixes) = (source, optimizationReportWarning, repaired)
        return {
            let report = ReportExporter.optimizationReport(
                run.report, outcome: run.outcome, preflight: preflight, proposal: proposal, reasons: reasons,
                counts: counts)
            let file =
                if let fixes {
                    try ReportExporter.repairFile(
                        ContentRepairReport(repair: fixes, copySize: run.report.resultSize, optimization: report),
                        of: name, as: kind, language: language)
                } else {
                    try ReportExporter.optimizationFile(report, of: name, as: kind, language: language)
                }
            return ReportFile(
                kind: file.kind, data: file.data, defaultName: file.defaultName, source: source,
                copy: run.outcome == .written ? SourceMark(run.report.target) : nil, warning: warning)
        }
    }
}
