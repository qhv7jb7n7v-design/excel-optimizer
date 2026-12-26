import XLCore
import XLReport

/// "Problems" of the screen (U-08, design 5.2 section 9): the problems by topic, the rest as notes. The words and
/// the grouping are those of the Markdown report (`ProblemDigest`).
extension ReportPresenter {
    /// `modules`: the title of the module that reported a code, for the details.
    func problems(
        _ findings: [Finding], isRepairable: Bool = false, modules: [FindingCode: String]
    ) -> [ReportProblemTopic] {
        let digest = ProblemDigest(
            findings, isRepairable: isRepairable, localizer: localizer, redaction: redaction,
            describe: { describe($0) })
        var nextID = 0
        return digest.topics.map { topic in
            ReportProblemTopic(
                topic: topic.topic, title: safe(topic.title),
                rows: topic.problems.map { problem in
                    nextID += 1
                    return ReportProblemRow(
                        finding: ReportFindingRow(
                            id: nextID, severity: problem.severity, message: safe(problem.head),
                            code: safe(problem.code.rawValue), module: modules[problem.code] ?? "",
                            objects: problem.places.map { safe($0) }),
                        wordings: problem.wordings.map { safe($0) },
                        why: problem.why.map { ReportFact(id: "why", label: problem.whyLabel, value: safe($0)) },
                        advice: problem.advice.map {
                            ReportFact(id: "advice", label: problem.adviceLabel, value: safe($0))
                        },
                        fix: problem.fix.map { line("md.problems.fix", $0) }, unlisted: problem.unlisted,
                        isRepairable: problem.isRepairable)
                })
        }
    }

    private func line(_ key: String, _ words: String) -> String {
        safe(localizer.string(key, [.literal(words)]))
    }
}
