import XLCore

/// "Problems" of the Markdown report (U-08): the findings that are problems, by topic, each with what it may lead to
/// and what to do. No actions. A finding listed here is not listed again below.
struct ProblemSection {
    let localizer: Localizer

    func lines(
        _ report: AnalysisReport, _ redaction: Redaction, without covered: [Finding],
        describe: (ObjectRef) -> String
    ) -> [String] {
        let findings = (report.findings + report.modules.flatMap(\.findings)).filter { !covered.contains($0) }
        let digest = ProblemDigest(
            findings,
            isRepairable: ProblemCatalog.isRepairable(findings, policy: report.policy, format: report.format),
            localizer: localizer, redaction: redaction, describe: describe)
        var lines = ["## " + text("md.section.problems"), ""]
        for topic in digest.topics {
            lines += ["### " + TextSafety.markdown(topic.title), ""]
            for problem in topic.problems { lines += self.lines(of: problem) }
            lines.append("")
        }
        if digest.topics.isEmpty { lines += [text("md.problems.none"), ""] }
        return lines
    }

    private func lines(of problem: ProblemDigest.Problem) -> [String] {
        let severity = problem.severity == .info ? "" : text("md.problems.severity.\(problem.severity.rawValue)") + " "
        let code = TextSafety.line(problem.code.rawValue).replacing("`", with: "'")
        var lines = ["- \(severity)`\(code)` — " + TextSafety.markdown(problem.head)]
        lines += problem.wordings.map { "  - " + TextSafety.markdown($0) }
        for (label, words) in [(problem.whyLabel, problem.why), (problem.adviceLabel, problem.advice)] {
            guard let words else { continue }
            lines += ["  - **" + TextSafety.markdown(label) + "**", "    - " + TextSafety.markdown(words)]
        }
        if !problem.places.isEmpty {
            lines.append("  - " + text("md.subjects", [.literal(problem.places.joined(separator: "; "))]))
        }
        if let fix = problem.fix { lines.append("  - " + text("md.problems.fix", [.literal(fix)])) }
        if problem.isRepairable { lines.append("  - " + text("md.problems.repair")) }
        return lines
    }

    private func text(_ key: String, _ arguments: [TextArgument] = []) -> String {
        TextSafety.markdown(localizer.string(key, arguments))
    }
}
