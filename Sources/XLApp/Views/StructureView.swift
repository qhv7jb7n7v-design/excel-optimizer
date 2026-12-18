import SwiftUI
import XLReport

/// The content of the section "Structure" (design 1.7 §2): the sheets as a table, the names, the macros, the
/// external links and the styles as numbers.
struct StructureView: View {
    let structure: ReportStructure
    let text: ReportText

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            ForEach(structure.notes, id: \.self) { note in
                Label(note, systemImage: "info.circle")
                    .fixedSize(horizontal: false, vertical: true)
            }
            block(.structureSheets) {
                if structure.sheets.isEmpty {
                    Text(text.shared("md.a02.noSheets"))
                } else {
                    AppKitBacked { StructureSheetTable(rows: structure.sheets, text: text) }
                }
            }
            block(.structureNames) {
                ReportFactGrid(facts: structure.names)
                if let note = structure.namesNote { Text(note) }
            }
            block(.structureMacros) {
                ReportFactGrid(facts: structure.macros)
            }
            block(.structureExternalLinks) {
                if structure.externalLinks.isEmpty {
                    Text(text.shared("md.a02.noLinks"))
                } else {
                    ExternalLinkList(rows: structure.externalLinks, text: text)
                }
            }
            block(.structureStyles) {
                ReportFactGrid(facts: structure.styles)
                if let note = structure.stylesNote {
                    Text(note).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func block(_ title: UIKey, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ReportSubheading(text(title))
            content()
        }
    }
}

struct StructureSheetTable: View {
    let rows: [ReportSheetRow]
    let text: ReportText
    @State private var order = [KeyPathComparator(\ReportSheetRow.id)]  // tab order

    var body: some View {
        Table(rows.sorted(using: order), sortOrder: $order) {
            TableColumn(text(.structurePosition), value: \.id) { row in
                NumberCell(row.position.map { text.localizer.integer(Int64($0)) } ?? "—")
            }
            .width(min: 28, ideal: 32)
            TableColumn(text(.structureName), value: \.name) { Text($0.name).help($0.name) }
                .width(min: 80, ideal: 120)
            TableColumn(text(.structureKind), value: \.kind) { Text($0.kind).lineLimit(1) }
                .width(min: 84, ideal: 96)
            TableColumn(text(.structureVisibility), value: \.visibility) { Text($0.visibility).lineLimit(1) }
                .width(min: 104, ideal: 116)
            TableColumn(text(.structureRange), value: \.range) { Text($0.range).help($0.range) }
                .width(min: 50, ideal: 70)
            TableColumn(text(.structureTables), value: \.tableCount) { count($0.tableCount) }
                .width(min: 48, ideal: 68)
            TableColumn(text(.structurePivotTables), value: \.pivotTableCount) { count($0.pivotTableCount) }
                .width(min: 48, ideal: 68)
            TableColumn(text(.structureCharts), value: \.chartCount) { count($0.chartCount) }
                .width(min: 48, ideal: 80)
            TableColumn(text(.structureComments), value: \.commentSortKey) { NumberCell($0.commentText) }
                .width(min: 48, ideal: 74)
            TableColumn(text(.weightPart), value: \.part) { Text($0.part).truncationMode(.middle).help($0.part) }
                .width(min: 60, ideal: 190)
        }
        .reportTableHeight(rows: rows.count)
    }

    private func count(_ value: Int) -> NumberCell {
        NumberCell(text.localizer.integer(Int64(value)))
    }
}

/// An address can be long, so every link is a block of lines, not a row of a table.
struct ExternalLinkList: View {
    let rows: [ReportExternalLinkRow]
    let text: ReportText

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 12) {
            ForEach(rows) { row in
                ReportFactGrid(facts: [
                    ReportFact(id: "target", label: text(.structureTarget), value: row.target),
                    ReportFact(id: "kind", label: text(.structureKind), value: row.kind),
                    ReportFact(id: "listed", label: text(.structureListed), value: row.listed),
                    ReportFact(id: "part", label: text(.weightPart), value: row.part),
                ])
                .accessibilityElement(children: .contain)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Lines "label — value".
struct ReportFactGrid: View {
    let facts: [ReportFact]

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 24, verticalSpacing: 4) {
            ForEach(facts) { fact in
                GridRow {
                    Text(fact.label)
                        .foregroundStyle(.secondary)
                    Text(fact.value)
                        .monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        }
        .textSelection(.enabled)
    }
}

extension ReportSheetRow {
    /// An unreadable count sorts before zero.
    var commentSortKey: Int { commentCount ?? -1 }
}
