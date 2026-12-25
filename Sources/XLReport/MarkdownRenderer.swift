/// The part of the Markdown report that only one module knows how to write. A module without a section
/// shows its status and findings; the sections of A-01…A-03 come with task 1.6.
public protocol ModuleSection: Sendable {
    var module: ModuleID { get }
    /// Lines of Markdown. Every value from the file goes through `TextSafety.markdown`, every sensitive one
    /// through `redaction` first.
    func lines(for report: any AnalyzerReport, localizer: Localizer, redaction: Redaction) -> [String]
    /// The same for a section whose words depend on what the other modules found.
    func lines(
        for report: any AnalyzerReport, among findings: [Finding], localizer: Localizer, redaction: Redaction
    ) -> [String]
}

extension ModuleSection {
    public func lines(
        for report: any AnalyzerReport, among findings: [Finding], localizer: Localizer, redaction: Redaction
    ) -> [String] {
        lines(for: report, localizer: localizer, redaction: redaction)
    }
}

public struct MarkdownRenderer: Sendable {
    private let localizer: Localizer
    private let sections: [ModuleID: any ModuleSection]

    public init(language: ReportLanguage, sections: [any ModuleSection] = []) {
        localizer = Localizer(language: language)
        self.sections = Dictionary(sections.map { ($0.module, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// A Markdown report is an export: with the in-memory profile, which hides nothing, the addresses are
    /// hashed all the same.
    public func render(_ report: AnalysisReport, redaction: Redaction) -> String {
        let redaction = redaction.profile == .interface ? Redaction.random(profile: .userJSON) : redaction
        var lines = ["# " + text("md.title"), ""]
        lines += file(report, redaction)
        lines += verdict(report)
        let counted = FindingOverlap.hasStyleCounts(report.modules.map(\.report))
        let covered = report.modules.flatMap(\.findings).filter {
            FindingOverlap.isCovered($0.code, byStyleCounts: counted)
        }
        lines += summary(report.summary, without: covered)
        // the place of "Problems" is this one line
        lines += ProblemSection(localizer: localizer).lines(report, redaction, without: covered, describe: describe)
        // what "Problems" lists is not listed again: the lists below hold the notes
        let notes = report.findings.filter { ProblemCatalog.topic(of: $0) == nil }
        let file = notes.isEmpty ? [] : findings(notes, level: "###", redaction)
        if !file.isEmpty { lines += ["## " + text("md.section.findings"), ""] + file }
        lines += modules(
            report.modules, among: report.findings + report.modules.flatMap(\.findings), redaction, counted: counted)
        return lines.joined(separator: "\n")
    }

    private func file(_ report: AnalysisReport, _ redaction: Redaction) -> [String] {
        let unknown = localizer.string("md.unknown")
        let name = (try? redaction.exported(report.file.name)) ?? "<hidden>"
        let size = report.file.size.map(localizer.byteCount) ?? unknown
        var lines = [
            "## " + text("md.section.file"), "",
            "- " + text("md.file.name", [.literal(name)]),
            "- " + text("md.file.size", [.literal(size)]),
            "- " + text("md.file.sha256", [.literal(report.file.sha256 ?? unknown)]),
        ]
        if let type = ReportWording(localizer).fileType(report.format) {
            lines.append("- " + text("md.file.type", [.literal(type)]))
        }
        lines.append("- " + text("md.file.version", [.literal(report.xloptVersion)]))
        return lines + [""]
    }

    private func verdict(_ report: AnalysisReport) -> [String] {
        var lines = [
            "## " + text("md.section.verdict"), "",
            "**" + text("md.verdict.\(report.summary.verdict.rawValue)") + "**", "",
        ]
        if !report.policy.writeBlockers.isEmpty {
            lines += [text("md.blockers"), ""]
            lines += report.policy.writeBlockers.map { "- " + text("md.blocker.\($0.rawValue)") }
            lines.append("")
        }
        if !report.policy.writeConfirmations.isEmpty {
            lines += [text("md.confirmations"), ""]
            lines += report.policy.writeConfirmations.map { "- " + text("md.confirmation.\($0.rawValue)") }
            lines.append("")
        }
        return lines
    }

    /// The counts are of what the report lists: `covered` findings are not in it.
    private func summary(_ summary: ReportSummary, without covered: [Finding]) -> [String] {
        let found = summary.findings
        func count(_ severity: Severity, _ all: Int) -> TextArgument {
            .integer(Int64(all - covered.count { $0.severity == severity }))
        }
        let ran = summary.modules
        return [
            "## " + text("md.section.summary"), "",
            "- "
                + text(
                    "md.summary.findings",
                    [count(.error, found.error), count(.warning, found.warning), count(.info, found.info)]),
            "- "
                + text(
                    "md.summary.modules",
                    [.integer(Int64(ran.completed)), .integer(Int64(ran.failed)), .integer(Int64(ran.skipped))]),
            "",
        ]
    }

    private func modules(
        _ modules: [ModuleEntry], among all: [Finding], _ redaction: Redaction, counted: Bool
    ) -> [String] {
        var lines = ["## " + text("md.section.modules"), ""]
        if modules.isEmpty { return lines + [text("md.modules.none"), ""] }
        for entry in modules {
            lines += ["### " + TextSafety.markdown(entry.module.rawValue), ""]
            switch entry.status {
            case .completed: lines.append(text("md.module.completed"))
            case .failed(let message), .skipped(let message):
                lines.append(TextSafety.markdown(localizer.text(message, redaction: redaction)))
            }
            lines.append("")
            if let report = entry.report, let section = sections[entry.module] {
                let body = section.lines(
                    for: report, among: all, localizer: localizer, redaction: redaction)
                if !body.isEmpty { lines += body + [""] }
            }
            let shown = entry.findings.filter { !FindingOverlap.isCovered($0.code, byStyleCounts: counted) }
            lines += findings(shown, level: "####", redaction)
        }
        return lines
    }

    /// Grouped by severity, the worst first; inside a group the order of the report.
    /// Without the problems; nothing at all when they were all there is.
    private func findings(_ all: [Finding], level: String, _ redaction: Redaction) -> [String] {
        if all.isEmpty { return [text("md.findings.none"), ""] }
        let findings = all.filter { ProblemCatalog.topic(of: $0) == nil }
        var lines: [String] = []
        for severity in [Severity.error, .warning, .info] {
            let group = findings.filter { $0.severity == severity }
            if group.isEmpty { continue }
            lines += ["\(level) " + text("md.severity.\(severity.rawValue)"), ""]
            for finding in group {
                let message = TextSafety.markdown(localizer.text(finding.message, redaction: redaction))
                let code = TextSafety.line(finding.code.rawValue).replacing("`", with: "'")
                lines.append("- `\(code)` — \(message)")
                if !finding.subjects.isEmpty {
                    let subjects = finding.subjects.map { describe($0) }.joined(separator: "; ")
                    lines.append("  - " + text("md.subjects", [.literal(subjects)]))
                }
            }
            lines.append("")
        }
        return lines
    }

    /// Plain text; the line it goes into is escaped as a whole.
    private func describe(_ subject: ObjectRef) -> String {
        switch subject {
        case .part(let part), .sheet(.part(let part)):
            part.rawValue
        case .sheet(.tabIndex(let index)):
            localizer.string("md.subject.tab", [.integer(Int64(index) + 1)])
        case .relationship(let source, let id):
            localizer.string("md.subject.relationship", [.literal(id), .part(source)])
        case .imageUsage(let source, let id):
            localizer.string("md.subject.image", [.literal(id), .part(source)])
        case .cellRange(let key, let ref):
            localizer.cellRange(key, ref)
        }
    }

    /// Our words with values in them, ready to stand in a Markdown line.
    private func text(_ key: String, _ arguments: [TextArgument] = []) -> String {
        TextSafety.markdown(localizer.string(key, arguments))
    }
}
