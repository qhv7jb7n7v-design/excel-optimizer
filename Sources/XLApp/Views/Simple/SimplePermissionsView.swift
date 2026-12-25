import SwiftUI

/// Step 3 of the simple view (design 6.1): one card with a checkbox for each question. The ticks are those of the
/// screen: the view keeps none of its own. The buttons of the step belong to the frame.
struct SimplePermissionsView: View {
    let screen: SimplePermissionsScreen
    /// `SimpleFlow.signatureHints`: every press without the signature is answered, also with the hint on the screen.
    var hintPresses = 0
    /// The id of the question and its new state.
    let toggle: (String, Bool) -> Void

    @FocusState private var keyboardFocus: String?
    @AccessibilityFocusState private var voiceOverFocus: String?

    var body: some View {
        ScrollViewReader { proxy in
            SimplePage {
                SimpleHeadline(title: screen.title, takesFocus: screen.signatureHint == nil)
                if let hint = screen.hint {
                    Text(hint)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                group(screen.questions, label: screen.title)
                if !screen.advanced.isEmpty {
                    if let title = screen.advancedTitle {
                        Text(title)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityAddTraits(.isHeader)
                    }
                    group(screen.advanced, label: screen.advancedTitle ?? "")
                }
                if let rest = screen.rest { SimpleDisclosureView(disclosure: rest) }
            }
            .onAppear { pointToSignature(proxy) }
            .onChange(of: hintPresses) { pointToSignature(proxy) }
        }
    }

    private func group(_ rows: [SimpleQuestionRow], label: String) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(rows) { row in
                card(row)
                // Right under the checkbox it speaks of: both are seen at once in the smallest window.
                if row.isRequired, let hint = screen.signatureHint {
                    Label(hint, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }

    private func card(_ row: SimpleQuestionRow) -> some View {
        Toggle(isOn: Binding(get: { row.isOn }, set: { toggle(row.id, $0) })) {
            VStack(alignment: .leading, spacing: 3) {
                Text(row.title).fontWeight(.semibold)
                Text(row.text).foregroundStyle(.secondary)
                if let figure = row.figure {
                    Text(figure).font(.callout).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 4)
        }
        .toggleStyle(.checkbox)
        .focused($keyboardFocus, equals: row.id)
        .accessibilityLabel(row.spoken)
        .accessibilityFocused($voiceOverFocus, equals: row.id)
        .padding(12)
        .background(
            row.isRequired ? Color.orange.opacity(0.14) : Color.primary.opacity(0.05),
            in: RoundedRectangle(cornerRadius: 9)
        )
        // the margins of the card tick too; the checkbox and its words answer by themselves
        .contentShape(Rectangle())
        .onTapGesture { toggle(row.id, !row.isOn) }
        // what turned out useless cannot be ticked any more, but a tick already there can be taken off
        .disabled(!row.isEnabled && !row.isOn)
        .id(row.id)
    }

    /// "Save the Copy…" without the signature: the hint is said, and the focus goes to the checkbox it means.
    private func pointToSignature(_ proxy: ScrollViewProxy) {
        guard let hint = screen.signatureHint, let row = screen.questions.first(where: \.isRequired) else { return }
        proxy.scrollTo(row.id, anchor: .top)
        Announcement.post(hint)
        Task { @MainActor in
            keyboardFocus = row.id
            voiceOverFocus = row.id
        }
    }
}
