import SwiftUI
import XLCore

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

/// One operation of the plan: the checkbox, the risk, its figure, the line about it, the warning of MEDIUM.
/// VoiceOver reads the card as one element ("…, low risk, saving 2.9 MB") with the state as its value.
struct OptimizeCard: View {
    let card: PlanCard
    let text: ReportText
    let isEnabled: Bool
    let toggle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: Binding(get: { card.isSelected }, set: { _ in toggle() })) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(card.title).font(.headline).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Label(card.riskLabel, systemImage: card.risk.symbol)
                            .foregroundStyle(card.risk.color)
                            .font(.callout)
                        Text(card.figure.text)
                            .font(.body.monospacedDigit())
                            .foregroundStyle(card.figure.isIfSelected ? .secondary : .primary)
                    }
                    if let summary = card.summary {
                        Text(summary).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    if let warning = card.warning {
                        Text(warning)  // the sentence has its own ⚠
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .toggleStyle(.checkbox)
            .disabled(!isEnabled)
            .accessibilityLabel(card.spoken)
            .accessibilityValue(card.spokenState)
            DisclosureGroup(text(.details)) {
                Text("\(text(.findingsCode)): \(card.code)").font(.callout).textSelection(.enabled)
            }
            .foregroundStyle(.secondary)
            .padding(.leading, 20)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }
}
