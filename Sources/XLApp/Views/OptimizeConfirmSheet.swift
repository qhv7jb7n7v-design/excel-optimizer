import SwiftUI
import XLCore
import XLReport

/// The sheet of confirmations (design 2.7 §3.4, О-3): one checkbox for each, "Continue" when all are ticked.
/// Nothing is remembered between saves (НФТ-5): the ticks live in this view only.
struct OptimizeConfirmSheet: View {
    let presentation: ConfirmationPresentation
    let text: ReportText
    let proceed: (Set<WriteConfirmation>) -> Void
    let cancel: () -> Void

    @State private var granted: Set<WriteConfirmation> = []
    @AccessibilityFocusState private var titleFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(text(.optimizeConfirmSheetTitle))
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($titleFocused)
            ForEach(presentation.items) { item in
                Toggle(isOn: binding(for: item.confirmation)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title).font(.headline)
                        Text(item.text)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.checkbox)
                .accessibilityLabel(item.title)
                .accessibilityHint(item.text)
            }
            HStack {
                Spacer()
                Button(text(.optimizeConfirmCancel), action: cancel).keyboardShortcut(.cancelAction)
                Button(text(.optimizeConfirmContinue)) { proceed(granted) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!presentation.isComplete(granted: granted))
            }
        }
        .padding(20)
        .frame(width: 480)
        .accessibilityElement(children: .contain)
        .onAppear { Task { @MainActor in titleFocused = true } }  // VoiceOver starts at the question
    }

    private func binding(for confirmation: WriteConfirmation) -> Binding<Bool> {
        Binding(
            get: { granted.contains(confirmation) },
            set: { isOn in
                if isOn { granted.insert(confirmation) } else { granted.remove(confirmation) }
            })
    }
}
