import SwiftUI
import XLReport

/// The content of the section "Styles" (card A-04): the cell styles, the lists of the style table and what it weighs.
struct StylesView: View {
    let styles: StylesDigest
    let text: ReportText

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            if let unavailable = styles.unavailable {
                Label(unavailable, systemImage: "info.circle")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !styles.named.isEmpty {
                block("md.a04.namedHeading") {
                    facts(styles.named)
                    if !styles.examples.isEmpty {
                        Text(text.shared("md.a04.examples"))
                        ForEach(Array(styles.examples.enumerated()), id: \.offset) { example in
                            Text(example.element)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if let slow = styles.slowNote {
                        Label(slow, systemImage: "tortoise")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if !styles.lists.isEmpty {
                block("md.a04.listsHeading") { StyleListGrid(rows: styles.lists, text: text) }
            }
            if let line = styles.weightLine {
                block("md.a04.weightHeading") {
                    Text(line).fixedSize(horizontal: false, vertical: true)
                    if !styles.weights.isEmpty { Text(text.shared("md.a04.bySection")) }
                    facts(styles.weights)
                }
            }
            if !styles.references.isEmpty {
                block("md.a04.referencesHeading") { facts(styles.references) }
            }
            ForEach(styles.notes, id: \.self) { note in
                Label(note, systemImage: "info.circle")
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func facts(_ items: [StylesDigest.Item]) -> some View {
        ReportFactGrid(facts: items.map { ReportFact(id: $0.id, label: $0.label, value: $0.value) })
    }

    private func block(_ key: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ReportSubheading(text.shared(key))
            content()
        }
    }
}

/// The lists with their three numbers. A row is read as one: the name and each number with its column.
struct StyleListGrid: View {
    let rows: [StylesDigest.List]
    let text: ReportText

    var body: some View {
        Grid(alignment: .trailingFirstTextBaseline, horizontalSpacing: 24, verticalSpacing: 4) {
            GridRow {
                Text(text.shared("md.column.list")).gridColumnAlignment(.leading)
                Text(text.shared("md.column.total"))
                Text(text.shared("md.column.unused"))
                Text(text.shared("md.column.duplicates"))
            }
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
            ForEach(rows) { row in
                GridRow {
                    Text(row.name)
                    Text(row.total)
                    Text(row.unused)
                    Text(row.duplicates)
                }
                .monospacedDigit()
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Self.spoken(row, text: text))
            }
        }
        .textSelection(.enabled)
    }

    static func spoken(_ row: StylesDigest.List, text: ReportText) -> String {
        "\(row.name). \(text.shared("md.column.total")): \(row.total). "
            + "\(text.shared("md.column.unused")): \(row.unused). "
            + "\(text.shared("md.column.duplicates")): \(row.duplicates)."
    }
}
