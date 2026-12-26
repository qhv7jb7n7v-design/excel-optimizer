import AppKit
import SwiftUI

/// What is under a checkbox of the repair and on its result (design 7.2 §3.5): one change is in sight at once, more are
/// behind a disclosure. Each change is one stop of VoiceOver; the whole text of a long one is a stop of its own.
struct RepairListView: View {
    let list: RepairList
    /// On the result nothing stands above a single change, so its title is drawn there.
    var titlesSingle = false
    /// "Save the List…": the panel and the write belong to the assembly.
    let save: () -> Void

    @Environment(\.opensSimpleDisclosures) private var opened
    /// nil until the user opens or closes it.
    @State private var isExpanded: Bool?

    var body: some View {
        if list.isInSight {
            VStack(alignment: .leading, spacing: 8) {
                if titlesSingle {
                    Text(list.title)
                        .fontWeight(.medium)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                }
                changes
            }
        } else {
            DisclosureGroup(isExpanded: Binding(get: { isExpanded ?? opened }, set: { isExpanded = $0 })) {
                changes.padding(.top, 8)
            } label: {
                Text(list.title).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var changes: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let hint = list.hint {
                Text(hint)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(list.rows) { RepairChangeView(row: $0) }
            if let more = list.more {
                Text(more)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(list.moreConsequences, id: \.self) { Text($0).fixedSize(horizontal: false, vertical: true) }
            if let button = list.save { RepairSaveListButton(button: button, save: save) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// "Save the List…" with what the file will hold.
struct RepairSaveListButton: View {
    let button: RepairSaveButton
    let save: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button(button.title, action: save)
                .accessibilityHint(button.warning)
            Text(button.warning)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// "Sheet “Prices”, B14", then what was and what will be.
private struct RepairChangeView: View {
    let row: RepairListRow

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.place).fontWeight(.medium)
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 2) {
                    pair(row.beforeTitle, row.before)
                    pair(row.afterTitle, row.after)
                }
                if let note = row.note { Text(note).foregroundStyle(.secondary) }
                ForEach(row.consequences, id: \.self) { Text($0) }
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(row.spoken)
            if let others = row.others { RepairOtherPlacesView(others: others) }
            ForEach(row.wholes, id: \.title) { RepairWholeTextView(whole: $0) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func pair(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title)
                .foregroundStyle(.secondary)
                .gridColumnAlignment(.leading)
            Text(value)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct RepairOtherPlacesView: View {
    let others: RepairOtherPlaces

    @Environment(\.opensSimpleDisclosures) private var opened
    @State private var isExpanded: Bool?

    var body: some View {
        DisclosureGroup(isExpanded: Binding(get: { isExpanded ?? opened }, set: { isExpanded = $0 })) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(others.places.enumerated()), id: \.offset) { _, place in
                    Text(place).fixedSize(horizontal: false, vertical: true)
                }
            }
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 4)
        } label: {
            Text(others.title).fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct RepairWholeTextView: View {
    let whole: RepairWholeText

    @Environment(\.opensSimpleDisclosures) private var opened
    @State private var isExpanded: Bool?

    var body: some View {
        DisclosureGroup(isExpanded: Binding(get: { isExpanded ?? opened }, set: { isExpanded = $0 })) {
            RepairTextBox(whole: whole)
                .frame(height: 130)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.2)))
                .padding(.top, 6)
        } label: {
            Text(whole.title).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A scrolled, read-only text of AppKit: a cell can hold far more than a `Text` lays out without a stall.
private struct RepairTextBox: NSViewRepresentable {
    let whole: RepairWholeText

    final class Coordinator { var shown: String? }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.isEditable = false
        view.isRichText = false
        view.font = .preferredFont(forTextStyle: .body)
        view.textColor = .labelColor
        view.textContainerInset = NSSize(width: 4, height: 6)
        // a file dropped here is for the window, not for this box
        view.unregisterDraggedTypes()
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView else { return }
        view.setAccessibilityLabel(whole.title)
        guard context.coordinator.shown != whole.content else { return }
        context.coordinator.shown = whole.content
        view.string = whole.text
    }
}
