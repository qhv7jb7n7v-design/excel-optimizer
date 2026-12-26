import SwiftUI

/// One checkbox of the step "Repair" (design 7.2): the consequence in the row of the tick, then the field of a new
/// sheet name and the changes. The tick is one stop of VoiceOver; the fields and the changes are stops of their own.
struct RepairRowView: View {
    let row: RepairRow
    let keyboard: FocusState<RepairAttention?>.Binding
    let voiceOver: AccessibilityFocusState<RepairAttention?>.Binding
    let perform: (RepairAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let notice = row.notice {
                Label(notice, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding([.top, .horizontal], 12)
            }
            RepairCheckbox(
                title: row.title, text: row.text, spoken: row.spoken, isOn: row.isOn, hint: row.notice ?? "",
                focus: RepairFocus(place: .question(row.id), keyboard: keyboard, voiceOver: voiceOver),
                toggle: { perform(.accept(row.id, $0)) })
            VStack(alignment: .leading, spacing: 10) {
                ForEach(row.names) { field($0) }
                RepairListView(list: row.list) { perform(.saveList) }
            }
            // under the words, not under the box
            .padding(.leading, 32)
            .padding([.trailing, .bottom], 12)
        }
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 9))
        .id(RepairAttention.question(row.id))
    }

    private func field(_ field: RepairNameField) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(field.label)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(true)
            TextField(
                field.label,
                text: Binding(get: { field.text }, set: { perform(.rename(field.id, $0)) })
            )
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            .frame(maxWidth: 320)
            .modifier(RepairFocus(place: .name(field.id), keyboard: keyboard, voiceOver: voiceOver))
            .accessibilityLabel(field.spoken)
            .accessibilityHint(field.error ?? "")
            if let error = field.error {
                Label(error, systemImage: "exclamationmark.circle")
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .id(RepairAttention.name(field.id))
    }
}

/// Lets the screen lead the keyboard and VoiceOver to this place.
struct RepairFocus: ViewModifier {
    let place: RepairAttention
    let keyboard: FocusState<RepairAttention?>.Binding
    let voiceOver: AccessibilityFocusState<RepairAttention?>.Binding

    func body(content: Content) -> some View {
        content.focused(keyboard, equals: place).accessibilityFocused(voiceOver, equals: place)
    }
}

/// A checkbox with its consequence, as on the step "Permissions" of 1.1: the margins of the card tick too.
struct RepairCheckbox: View {
    let title: String
    let text: String
    let spoken: String
    let isOn: Bool
    var hint = ""
    var focus: RepairFocus?
    let toggle: (Bool) -> Void

    var body: some View {
        if let focus {
            checkbox.modifier(focus).modifier(margins)
        } else {
            checkbox.modifier(margins)
        }
    }

    private var margins: RepairCheckboxMargins { RepairCheckboxMargins { toggle(!isOn) } }

    private var checkbox: some View {
        Toggle(isOn: Binding(get: { isOn }, set: toggle)) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fontWeight(.semibold)
                Text(text).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 4)
        }
        .toggleStyle(.checkbox)
        .accessibilityLabel(spoken)
        .accessibilityHint(hint)
    }
}

private struct RepairCheckboxMargins: ViewModifier {
    let toggle: () -> Void

    func body(content: Content) -> some View {
        content.padding(12).contentShape(Rectangle()).onTapGesture(perform: toggle)
    }
}
