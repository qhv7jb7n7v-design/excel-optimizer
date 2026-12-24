import XLCore

/// "Problems" of the Markdown report (U-08): the findings that are problems, by topic, the same ones of different
/// sheets as one, each with what it may lead to and what to do. No actions.
struct ProblemSection {
    /// Places of one problem that are named; the rest are counted.
    static let placeLimit = 100
    /// Different wordings of one problem that are listed; the rest are counted.
    static let wordingLimit = 10

    let localizer: Localizer

    func lines(
        _ report: AnalysisReport, _ redaction: Redaction, without covered: [Finding],
        describe: (ObjectRef) -> String
    ) -> [String] {
        let findings = (report.findings + report.modules.flatMap(\.findings)).filter { !covered.contains($0) }
        var lines = ["## " + text("md.section.problems"), ""]
        var isEmpty = true
        for topic in ProblemTopic.allCases {
            let here = findings.filter { ProblemCatalog.topic(of: $0) == topic }
            if here.isEmpty { continue }
            isEmpty = false
            lines += ["### " + text("md.problems.topic.\(topic.rawValue)"), ""]
            let groups = Dictionary(grouping: here, by: \.code)
                .map { code, findings in (code: code, findings: findings.inReportOrder) }
                .sorted { left, right in
                    let a = left.findings.map(\.severity).max() ?? .info
                    let b = right.findings.map(\.severity).max() ?? .info
                    return a == b ? left.code < right.code : a > b
                }
            for group in groups { lines += problem(group.code, group.findings, redaction, describe) }
            lines.append("")
        }
        if isEmpty { lines += [text("md.problems.none"), ""] }
        return lines
    }

    private func problem(
        _ code: FindingCode, _ findings: [Finding], _ redaction: Redaction, _ describe: (ObjectRef) -> String
    ) -> [String] {
        var wordings: [String] = []
        for finding in findings {
            let message = localizer.text(finding.message, redaction: redaction)
            if !wordings.contains(message) { wordings.append(message) }
        }
        var head = wordings.first ?? code.rawValue
        if findings.count > 1 {
            head =
                wordings.count == 1
                ? head + " " + localizer.string("md.problems.times", [.integer(Int64(findings.count))])
                : localizer.string("md.problems.cases", [.integer(Int64(findings.count))])
        }
        var lines = ["- " + TextSafety.markdown(head)]
        if wordings.count > 1 {
            lines += wordings.prefix(Self.wordingLimit).map { "  - " + TextSafety.markdown($0) }
            if wordings.count > Self.wordingLimit {
                let more = Int64(wordings.count - Self.wordingLimit)
                lines.append("  - " + text("md.problems.more", [.integer(more)]))
            }
        }
        let kind = ProblemCatalog.kind(of: code)
        if kind != nil {
            lines.append("  - " + text("md.problems.why", [.literal(localizer.string("problem.\(code.rawValue).why"))]))
            lines.append(
                "  - " + text("md.problems.advice", [.literal(localizer.string("problem.\(code.rawValue).advice"))]))
        }
        var places: [ObjectRef] = []
        var seen: Set<ObjectRef> = []
        for subject in findings.flatMap(\.subjects) where seen.insert(subject).inserted { places.append(subject) }
        if !places.isEmpty {
            var named = places.prefix(Self.placeLimit).map(describe).joined(separator: "; ")
            if places.count > Self.placeLimit {
                named +=
                    "; "
                    + localizer.string(
                        "md.problems.more", [.integer(Int64(places.count - Self.placeLimit))])
            }
            lines.append("  - " + text("md.subjects", [.literal(named)]))
        }
        if let operation = kind?.operation {
            let title = localizer.string("md.optimize.opname.\(operation.rawValue)")
            lines.append("  - " + text("md.problems.fix", [.literal(title)]))
        }
        return lines
    }

    private func text(_ key: String, _ arguments: [TextArgument] = []) -> String {
        TextSafety.markdown(localizer.string(key, arguments))
    }
}
