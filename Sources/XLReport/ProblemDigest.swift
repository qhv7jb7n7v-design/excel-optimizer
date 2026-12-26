import XLCore

/// "Problems" as the screen and the Markdown report both show them: by topic, the same ones of different sheets as
/// one. The words are not escaped: each of the two does that in its own way.
public struct ProblemDigest: Sendable {
    /// Places of one problem that are named; the rest are counted.
    public static let placeLimit = 100
    /// Different wordings of one problem that are listed; the rest are counted.
    public static let wordingLimit = 20

    public struct Topic: Sendable {
        public let topic: ProblemTopic
        public let title: String
        /// The most severe first.
        public let problems: [Problem]
    }

    public struct Problem: Sendable {
        public let code: FindingCode
        public let severity: Severity
        public let head: String
        /// Empty when every finding says the same as `head`; ends with "and more" past the limit.
        public let wordings: [String]
        /// How many more there are past the limit: the number in that last line.
        public let unlisted: Int
        /// The labels of the two texts: a note is not a threat, so it says why it matters.
        public let whyLabel, adviceLabel: String
        /// nil for a code the catalog does not know.
        public let why, advice: String?
        /// Each once; ends with "and more" past the limit.
        public let places: [String]
        /// The name of the operation that can fix it.
        public let fix: String?
        /// "Repair the Workbook" can take it away.
        public let isRepairable: Bool
    }

    public let topics: [Topic]

    /// - Parameter isRepairable: `ProblemCatalog.isRepairable` of the workbook.
    public init(
        _ findings: [Finding], isRepairable: Bool = false, localizer: Localizer, redaction: Redaction,
        describe: (ObjectRef) -> String
    ) {
        topics = ProblemTopic.allCases.compactMap { topic in
            let here = findings.filter { ProblemCatalog.topic(of: $0) == topic }
            if here.isEmpty { return nil }
            // a note does not go under the heading of a warning, though both have one code
            let problems = Dictionary(grouping: here) { Group(code: $0.code, severity: $0.severity) }
                .map { group, findings in
                    Self.problem(
                        group, findings.inReportOrder, isRepairable && topic == .opening, localizer, redaction,
                        describe)
                }
                .sorted { $0.severity == $1.severity ? $0.code < $1.code : $0.severity > $1.severity }
            return Topic(
                topic: topic, title: localizer.string("md.problems.topic.\(topic.rawValue)"), problems: problems)
        }
    }

    private struct Group: Hashable {
        let code: FindingCode
        let severity: Severity
    }

    private static func problem(
        _ group: Group, _ findings: [Finding], _ isRepairable: Bool, _ localizer: Localizer, _ redaction: Redaction,
        _ describe: (ObjectRef) -> String
    ) -> Problem {
        let (code, severity) = (group.code, group.severity)
        func more(_ count: Int) -> String {
            localizer.string("md.problems.more", [.integer(Int64(count))])
        }
        var wordings: [String] = []
        var said: Set<String> = []
        for finding in findings {
            let message = localizer.text(finding.message, redaction: redaction)
            if said.insert(message).inserted { wordings.append(message) }
        }
        var head = wordings.first ?? code.rawValue
        if findings.count > 1 {
            head =
                wordings.count == 1
                ? head + " " + localizer.string("md.problems.times", [.integer(Int64(findings.count))])
                : localizer.string("md.problems.cases", [.integer(Int64(findings.count))])
        }
        var listed = wordings.count > 1 ? Array(wordings.prefix(wordingLimit)) : []
        if wordings.count > wordingLimit { listed.append(more(wordings.count - wordingLimit)) }

        var subjects: [ObjectRef] = []
        var seen: Set<ObjectRef> = []
        for subject in findings.flatMap(\.subjects) where seen.insert(subject).inserted { subjects.append(subject) }
        var places = subjects.prefix(placeLimit).map(describe)
        if subjects.count > placeLimit { places.append(more(subjects.count - placeLimit)) }

        let kind = ProblemCatalog.kind(of: code)
        // one topic never has both forms of a code
        let form = findings.allSatisfy(ProblemCatalog.isMinor) ? "Minor" : ""
        let advice = findings.allSatisfy(ProblemCatalog.isInNames) ? "adviceNames" : "advice" + form
        return Problem(
            code: code, severity: severity, head: head, wordings: listed,
            unlisted: max(0, wordings.count - wordingLimit),
            whyLabel: localizer.string(severity == .info ? "md.problems.whyNote" : "md.problems.why"),
            adviceLabel: localizer.string("md.problems.advice"),
            why: kind.map { _ in localizer.string("problem.\(code.rawValue).why\(form)") },
            advice: kind.map { _ in localizer.string("problem.\(code.rawValue).\(advice)") }, places: places,
            fix: kind?.operation.map { localizer.string("md.optimize.opname.\($0.rawValue)") },
            isRepairable: isRepairable)
    }
}
