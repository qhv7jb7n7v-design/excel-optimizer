import SwiftUI
import XLCore
import XLReport

/// The section "Problems": what is wrong, what it may lead to and what to do, by topic; under it the other findings,
/// closed. No actions (U-08).
struct ProblemsView: View {
    let topics: [ReportProblemTopic]
    let notes: [ReportFindingGroup]
    let text: ReportText

    var body: some View {
        ReportHeading(text(.sectionFindings))
        if topics.isEmpty {
            Text(text.shared("md.problems.none"))
                .foregroundStyle(.secondary)
        }
        ForEach(topics) { topic in
            VStack(alignment: .leading, spacing: 12) {
                ReportSubheading(topic.title)
                ForEach(topic.rows) { row in
                    ProblemRow(problem: row, text: text)
                }
            }
        }
        if !notes.isEmpty {
            DisclosureGroup(title) {
                VStack(alignment: .leading, spacing: 16) {
                    FindingsGroups(groups: notes, text: text)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 8)
            }
        }
    }

    private var title: String {
        let count = notes.reduce(0) { $0 + $1.rows.count }
        return text.localizer.string(UIKey.findingsNotes.rawValue, [.integer(Int64(count))])
    }
}

struct ProblemRow: View {
    let problem: ReportProblemRow
    let text: ReportText

    private var finding: ReportFindingRow { problem.finding }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: finding.severity.symbol)
                .foregroundStyle(finding.severity.color)
                .accessibilityHidden(true)  // the message says it
            VStack(alignment: .leading, spacing: 4) {
                line(finding.message)
                    .accessibilityLabel(Self.spoken(problem, text: text))
                ForEach(problem.wordings.indices, id: \.self) { index in
                    line(problem.wordings[index]).padding(.leading, 12)
                }
                if let why = problem.why { labelled(why) }
                if let advice = problem.advice { labelled(advice) }
                if let fix = problem.fix { line(fix) }
                DisclosureGroup(text(.details)) {
                    FindingDetails(finding: finding, text: text)
                }
                .foregroundStyle(.secondary)
            }
        }
    }

    /// The head of a problem is one stop: how serious it is and what it is.
    static func spoken(_ problem: ReportProblemRow, text: ReportText) -> String {
        "\(text(problem.finding.severity.spokenKey)). \(problem.finding.message)"
    }

    private func labelled(_ fact: ReportFact) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(fact.label).fontWeight(.semibold)
            line(fact.value)
        }
        .foregroundStyle(.secondary)
        .padding(.top, 2)
        // one stop: the label and what it labels
        .accessibilityElement(children: .combine)
    }

    private func line(_ words: String) -> some View {
        Text(words)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }
}
