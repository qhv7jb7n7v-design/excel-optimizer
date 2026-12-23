import SwiftUI
import XLCore
import XLReport

extension RiskLevel {
    /// A shape as well as a word: the risk is not told by the color alone.
    var symbol: String {
        switch self {
        case .low: "checkmark.shield"
        case .medium: "exclamationmark.triangle"
        case .high: "xmark.octagon"
        }
    }

    var color: Color {
        switch self {
        case .low: .green
        case .medium: .orange
        case .high: .red
        }
    }
}

/// The risk in words with its shape; the words keep the color of the text, so that they can be read on any background.
struct RiskLine: View {
    let risk: RiskLevel
    let words: String

    var body: some View {
        Label {
            Text(words).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: risk.symbol).foregroundStyle(risk.color)
        }
    }
}

/// A figure that is made exact later: it takes the width of its rough form from the start, so that nothing beside it
/// moves when "≈" goes.
struct SteadyFigure: View {
    let words: String
    var alignment: Alignment = .leading

    private static let rough = "≈\u{A0}"

    var body: some View {
        ZStack(alignment: alignment) {
            Text(words.contains(Self.rough) ? words : Self.rough + words).hidden().accessibilityHidden(true)
            Text(words)
        }
        .monospacedDigit()
    }
}

/// One operation of the plan (design 3.2, section 7): the checkbox, its figure with what stands under it, what will
/// happen, "was N, will be M", the risk in words, and what will be lost.
/// VoiceOver reads the card as one element ("…, low risk, saving 2.9 MB") with the state as its value; what
/// happens and the code are its hint.
struct OptimizeCard: View {
    /// One width for all the cards: the figures stand in a column, and the text beside them never wraps anew.
    static let figureWidth: CGFloat = 170

    let card: PlanCard
    let text: ReportText
    let isEnabled: Bool
    let toggle: () -> Void
    /// False while a sheet, the panel or a write is on.
    var isActive = true
    /// A group of names inside the card.
    var toggleGroup: (OpportunityID) -> Void = { _ in }
    /// "Show the list…" of a card of names or links.
    var showList: () -> Void = {}

    /// "Rows with a format past the data: 25 now, 5 after"
    static func planned(_ counts: [OptimizationCount], _ text: ReportText) -> [String] {
        counts.map { count in
            text.localizer.string(
                "md.optimize.count.\(count.what.rawValue).planned",
                [
                    .literal(text.localizer.integer(count.before)), .literal(text.localizer.integer(count.after)),
                ])
        }
    }

    var body: some View {
        let planned = Self.planned(card.counts, text)
        VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: Binding(get: { card.isSelected }, set: { _ in toggle() })) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(card.title).font(.headline)
                            if let summary = card.summary {
                                Text(summary).foregroundStyle(.secondary)
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        figure
                    }
                    if let sheets = card.sheets {
                        Text(sheets).font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(planned, id: \.self) { line in
                        Text(line).font(.callout.monospacedDigit()).fixedSize(horizontal: false, vertical: true)
                    }
                    RiskLine(risk: card.risk, words: card.riskLabel).font(.callout)
                    ForEach(card.notes, id: \.self) { line in
                        Text(line).font(.callout.monospacedDigit()).fixedSize(horizontal: false, vertical: true)
                    }
                    if let warning = card.warning {
                        Text(warning)  // the sentence has its own ⚠
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .toggleStyle(.checkbox)
            .disabled(!isEnabled)
            .accessibilityLabel(OptimizeSpeech.card(card, counts: planned, text: text))
            .accessibilityValue(card.spokenState)
            .accessibilityHint(OptimizeSpeech.hint(card, text: text))
            if !card.groups.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(card.groups) { group in
                        Toggle(isOn: Binding(get: { group.isTicked }, set: { _ in toggleGroup(group.id) })) {
                            Text(group.title).fixedSize(horizontal: false, vertical: true)
                        }
                        .toggleStyle(.checkbox)
                        .disabled(!card.groupsAnswer || !isActive)
                    }
                }
                .padding(.leading, 20)
                .accessibilityElement(children: .contain)
                .accessibilityLabel(text(.optimizeNamesGroups))
            }
            if card.hasList {
                Button(text(.optimizeNamesShowList), action: showList)
                    .padding(.leading, 20)
            }
            DisclosureGroup(text(.details)) {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(card.allSheets.enumerated()), id: \.offset) { _, name in
                        Text(name).fixedSize(horizontal: false, vertical: true)
                    }
                    Text("\(text(.findingsCode)): \(card.code)").textSelection(.enabled)
                }
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .foregroundStyle(.secondary)
            .padding(.leading, 20)
            // one card, one stop: the code it hides is in the hint of the card
            .accessibilityHidden(true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }

    private var figure: some View {
        VStack(alignment: .trailing, spacing: 2) {
            Text(card.figure.text)
                .font(.headline.monospacedDigit())
                .foregroundStyle(card.figure.isIfSelected ? .secondary : .primary)
            if let detail = card.detail {
                Text(detail).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.trailing)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: Self.figureWidth, alignment: .trailing)
    }
}
