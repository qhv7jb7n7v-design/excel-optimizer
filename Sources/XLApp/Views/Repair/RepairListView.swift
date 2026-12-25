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
            ForEach(list.rows) { RepairChangeView(row: $0) }
            if let more = list.more {
                Text(more)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let button = list.save { saving(button) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func saving(_ button: RepairSaveButton) -> some View {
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
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(row.spoken)
            if let whole = row.whole { RepairWholeTextView(whole: whole) }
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

private struct RepairWholeTextView: View {
    let whole: RepairWholeText

    @Environment(\.opensSimpleDisclosures) private var opened
    @State private var isExpanded: Bool?

    var body: some View {
        DisclosureGroup(isExpanded: Binding(get: { isExpanded ?? opened }, set: { isExpanded = $0 })) {
            RepairTextBox(text: whole.text, label: whole.title)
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
    let text: String
    let label: String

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
        view.setAccessibilityLabel(label)
        if view.string != text { view.string = text }
    }
}

/// The file of "Save the List…": CSV that a spreadsheet opens as text only. The cells come from the workbook, so one
/// that would be read as a formula gets an apostrophe in front (design 7.2 §3.5).
enum RepairListCSV {
    /// What Excel splits a CSV at: ";" where the comma is the decimal separator.
    static func separator(for locale: Locale) -> Character {
        locale.decimalSeparator == "," ? ";" : ","
    }

    /// UTF-8 with the mark that makes Excel read it as such, every cell quoted, lines ended by CR LF.
    static func data(_ file: RepairListFile, separator: Character = separator(for: .current)) -> Data {
        let lines = ([file.header] + file.records).map { record in
            record.map(cell).joined(separator: String(separator))
        }
        return Data(("\u{FEFF}" + lines.map { $0 + "\r\n" }.joined()).utf8)
    }

    /// The signs that begin a formula, their full width forms, and the blanks a spreadsheet may skip before them.
    private static let dangerous: Set<Unicode.Scalar> = [
        "=", "+", "-", "@", "\t", "\r", "\n", "\u{FF1D}", "\u{FF0B}", "\u{FF0D}", "\u{FF20}",
    ]

    static func cell(_ value: String) -> String {
        // by scalars: "=" with a combining mark is one `Character` and still begins a formula
        let isDangerous = value.unicodeScalars.first.map(dangerous.contains) ?? false
        var quoted = isDangerous ? "\"'" : "\""
        for scalar in value.unicodeScalars {
            if scalar == "\"" { quoted.unicodeScalars.append("\"") }
            quoted.unicodeScalars.append(scalar)
        }
        return quoted + "\""
    }
}
