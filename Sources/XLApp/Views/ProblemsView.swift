import SwiftUI
import XLCore
import XLReport

/// The repair of the file and the way to its step.
struct RepairContext {
    let model: ContentModel
    let open: @MainActor () -> Void
    /// Of the workbook without what the repair takes away; the overview shows it instead of "can only be inspected".
    var verdict: VerdictPresentation?
    /// The optimization that goes on without it: nothing begins over its write.
    var ordinary: OptimizationModel?
}

/// "Repair the Workbook" in the advanced view: under the reasons why Excel may not open it, and in place of the plan of
/// the optimization. Gone when the workbook is repaired.
struct RepairOffer: View {
    let context: RepairContext
    let text: ReportText
    let lead: Lead

    /// What stands over the button.
    enum Lead {
        case canFix, first, opens

        func key(_ mode: XLCore.ContentMode, isBlocked: Bool) -> UIKey {
            let isGoogle = mode == .adapt
            if isBlocked { return isGoogle ? .googleAdvNoCopy : .repairAdvNoCopy }
            return switch self {
            case .canFix: isGoogle ? .googleAdvCanAdapt : .repairAdvCanFix
            case .first: isGoogle ? .googleAdvFirst : .repairAdvFirst
            case .opens: .googleAdvOpens
            }
        }
    }

    /// "Repair the Workbook" or "Adapt for Excel"; "Show the Reason" when neither will be.
    static func title(_ context: RepairContext) -> UIKey {
        if isBlocked(context.model.state) { return .repairAdvWhy }
        return context.model.mode == .adapt ? .googleStart : .repairStart
    }

    /// Something that nobody can put right for the user: the step says what.
    static func isBlocked(_ state: RepairState) -> Bool {
        if case .blocked = state { true } else { false }
    }

    /// There is no way from a finding to the repair: it is done, or a cause stays and there is none.
    static func isClosed(_ state: RepairState) -> Bool { isOver(state) || isBlocked(state) }

    /// Not over a write, a sheet or a panel of the ordinary copy.
    static func isHeld(_ context: RepairContext) -> Bool {
        context.ordinary.map { $0.isWriting || $0.isChoosing } == true
    }

    static func isOver(_ state: RepairState) -> Bool {
        if case .repaired = state { true } else { false }
    }

    var body: some View {
        let state = context.model.state
        if !Self.isOver(state) {
            VStack(alignment: .leading, spacing: 8) {
                Text(text(lead.key(context.model.mode, isBlocked: Self.isBlocked(state))))
                    .fixedSize(horizontal: false, vertical: true)
                Button(text(Self.title(context)), action: context.open)
                    .buttonStyle(.borderedProminent)
                    .disabled(Self.isHeld(context))
            }
        }
    }
}

/// The section "Problems": what is wrong, what it may lead to and what to do, by topic; under it the other findings,
/// closed. Its one action is the repair, when there is one (U-08, design 7.2).
struct ProblemsView: View {
    let topics: [ReportProblemTopic]
    let notes: [ReportFindingGroup]
    let text: ReportText
    var repair: RepairContext?
    /// Under the topic of the workbooks of other programs.
    var adaptation: RepairContext?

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
                    ProblemRow(problem: row, text: text, repair: road(row))
                }
                if topic.topic == .opening, let repair {
                    RepairOffer(context: repair, text: text, lead: .canFix)
                }
                if topic.topic == .compatibility, let adaptation, let offer = adaptation.model.offer {
                    if offer == .open {
                        RepairOffer(context: adaptation, text: text, lead: .opens)
                    } else {
                        Text(ContentPresenter(language: text.localizer.language, mode: .adapt).said(offer))
                            .fixedSize(horizontal: false, vertical: true)
                    }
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

    /// From a finding to the step that corrects it. A repair leaves alone what Excel opens the workbook with.
    func road(_ row: ReportProblemRow) -> RepairContext? {
        if row.isRepairable, let repair, !RepairOffer.isClosed(repair.model.state) { return repair }
        guard ProblemCatalog.isAdaptable(row.finding.code) else { return nil }
        if let adaptation, adaptation.model.isOffered { return adaptation }
        return repair.flatMap { $0.model.mode == .repair || RepairOffer.isClosed($0.model.state) ? nil : $0 }
    }

    private var title: String {
        let count = notes.reduce(0) { $0 + $1.rows.count }
        return text.localizer.string(UIKey.findingsNotes.rawValue, [.integer(Int64(count))])
    }
}

struct ProblemRow: View {
    let problem: ReportProblemRow
    let text: ReportText
    /// Opens the step that corrects it; nil: there is none.
    var repair: RepairContext?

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
                if let repair {
                    Button(text(RepairOffer.title(repair)), action: repair.open).buttonStyle(.link)
                        .disabled(RepairOffer.isHeld(repair))
                }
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
