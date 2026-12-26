import SwiftUI

/// "Look at these yourself": the places of a workbook of Google Sheets that stay as they are. No checkbox: nothing here
/// is asked about.
struct RepairNotesView: View {
    let notes: RepairNotes
    let save: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            words(notes.lead).foregroundStyle(.secondary)
            ForEach(notes.groups) { group in
                VStack(alignment: .leading, spacing: 4) {
                    words(group.title).fontWeight(.medium)
                    words(group.text).foregroundStyle(.secondary)
                    ForEach(group.places.indices, id: \.self) { index in
                        words(group.places[index])
                            .textSelection(.enabled)
                            .padding(.leading, 12)
                    }
                    if let more = group.more { words(more).foregroundStyle(.secondary) }
                }
                .accessibilityElement(children: .contain)
            }
            if let button = notes.save { RepairSaveListButton(button: button, save: save) }
        }
    }

    private func words(_ text: String) -> some View {
        Text(text)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The same on the result, closed. The list over it is saved with these places.
struct RepairNotesDisclosure: View {
    let notes: RepairNotes?

    @Environment(\.opensSimpleDisclosures) private var opened
    /// nil until the user opens or closes it.
    @State private var isExpanded: Bool?

    var body: some View {
        if let notes {
            DisclosureGroup(isExpanded: Binding(get: { isExpanded ?? opened }, set: { isExpanded = $0 })) {
                RepairNotesView(notes: notes, save: {}).padding(.top, 8)
            } label: {
                Text(notes.title).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
