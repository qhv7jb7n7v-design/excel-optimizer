import SwiftUI
import XLCore
import XLReport

/// The sheet of confirmations (design 2.7 §3.4, О-3): one checkbox for each, "Continue" when all are ticked.
/// Six of them do not fit into a small window: the list scrolls then, the question and the buttons stay in view.
/// Nothing is remembered between saves (НФТ-5): the ticks live in this view only.
struct OptimizeConfirmSheet: View {
    /// The title and the buttons with the margins take the rest of the smallest window.
    static let listHeight = WindowMetrics.minimumHeight - 140

    let presentation: ConfirmationPresentation
    let text: ReportText
    let proceed: (Set<WriteConfirmation>) -> Void
    let cancel: () -> Void
    /// The items the user may refuse alone; what the workbook itself asks for is not among them.
    var droppable: Set<WriteConfirmation> = []
    var drop: (WriteConfirmation) -> Void = { _ in }

    /// "Do not do this" starts where the text of the checkbox does.
    private static let dropIndent: CGFloat = 20

    @State private var granted: Set<WriteConfirmation> = []
    @AccessibilityFocusState private var titleFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title)
                .font(.title3.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused($titleFocused)
            ViewThatFits(in: .vertical) {
                list
                VStack(spacing: 0) {
                    Divider()
                    ScrollView { list.padding(.vertical, 12).padding(.trailing, 12) }
                        .scrollIndicators(.visible)
                        .scrollIndicatorsFlash(onAppear: true)
                    Divider()
                }
            }
            .frame(maxHeight: Self.listHeight)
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

    private var list: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let opening = presentation.opening { notice(opening) }
            ForEach(presentation.items) { item in
                row(item)
            }
            ForEach(presentation.warnings, id: \.self) { warning in
                Label(warning, systemImage: "exclamationmark.triangle")
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(_ item: ConfirmationItem) -> some View {
        VStack(alignment: .leading, spacing: 4) {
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
            if droppable.contains(item.confirmation) {
                Button(text(.optimizeConfirmDrop)) { refuse(item.confirmation) }
                    .buttonStyle(.link)
                    .padding(.leading, Self.dropIndent)
                    .accessibilityLabel(
                        text.localizer.string(UIKey.optimizeConfirmDropSpoken.rawValue, [.literal(item.title)]))
            }
        }
    }

    /// The tick of the item goes with it, the others stay. The button under VoiceOver goes too: back to the question.
    private func refuse(_ confirmation: WriteConfirmation) {
        granted.remove(confirmation)
        titleFocused = false
        drop(confirmation)
        Task { @MainActor in titleFocused = true }
    }

    /// With nothing to tick the sheet is the notice, and takes its title.
    private var title: String {
        if presentation.items.isEmpty, let opening = presentation.opening { return TextSafety.line(opening.title) }
        return text(.optimizeConfirmSheetTitle)
    }

    private func notice(_ opening: OpeningWarning) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                if !presentation.items.isEmpty {
                    Text(TextSafety.line(opening.title)).font(.headline)
                }
                ForEach(opening.reasons.indices, id: \.self) { index in
                    Text(TextSafety.line(opening.reasons[index])).fixedSize(horizontal: false, vertical: true)
                }
                Text(TextSafety.line(opening.note))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func binding(for confirmation: WriteConfirmation) -> Binding<Bool> {
        Binding(
            get: { granted.contains(confirmation) },
            set: { isOn in
                if isOn { granted.insert(confirmation) } else { granted.remove(confirmation) }
            })
    }
}
