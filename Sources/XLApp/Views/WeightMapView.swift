import Charts
import SwiftUI
import XLReport

/// The content of the section "Weight Map" (design 1.7 §2): the categories as a chart with the same numbers in
/// a table, the sheets with their parts, all parts and the unaccounted bytes.
struct WeightMapView: View {
    let map: ReportWeightMap
    let text: ReportText

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 8) {
                ReportSubheading(text(.weightChart))
                WeightMapChart(categories: map.categories, text: text)
                AppKitBacked { WeightCategoryTable(rows: map.categories, text: text) }
            }
            if !map.sheets.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ReportSubheading(text(.weightSheets))
                    AppKitBacked { WeightSheetTable(rows: map.sheets, text: text) }
                    DisclosureGroup(text(.weightSheetParts)) {
                        WeightSheetParts(rows: map.sheets)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                ReportSubheading(text(.weightParts))
                AppKitBacked { WeightPartTable(rows: map.parts, text: text) }
            }
            Text(map.unaccountedLine)
        }
    }
}

/// Horizontal bars, the heaviest on top. The table under it says the same in words.
struct WeightMapChart: View {
    let categories: [ReportCategoryRow]
    let text: ReportText

    private static let barHeight: CGFloat = 26

    var body: some View {
        Chart(categories) { row in
            BarMark(x: .value(text(.weightWeight), row.footprint), y: .value(text(.weightCategory), row.name))
                .foregroundStyle(Color.accentColor)
                .accessibilityLabel(row.name)
                .accessibilityValue("\(row.footprintText), \(row.shareText)")
        }
        .chartYScale(domain: categories.map(\.name))
        .chartYAxis {
            AxisMarks(preset: .extended, position: .leading) { value in
                if let name = value.as(String.self) {
                    // the label of a category starts at the middle of its band: half a row down centres it
                    AxisValueLabel {
                        Text(name).offset(y: Self.barHeight / 2)
                    }
                }
            }
        }
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 4)) { value in
                AxisGridLine()
                if let bytes = value.as(Int64.self) {
                    AxisValueLabel(text.localizer.byteCount(bytes))
                }
            }
        }
        .frame(height: CGFloat(categories.count) * Self.barHeight + 24)
        .accessibilityLabel(text(.weightChart))
    }
}

struct WeightCategoryTable: View {
    let rows: [ReportCategoryRow]
    let text: ReportText
    @State private var order = [KeyPathComparator(\ReportCategoryRow.footprint, order: .reverse)]

    var body: some View {
        Table(rows.sorted(using: order), sortOrder: $order) {
            TableColumn(text(.weightCategory), value: \.name) { Text($0.name).help($0.name) }
                .width(min: 120, ideal: 210)
            TableColumn(text(.weightWeight), value: \.footprint) { NumberCell($0.footprintText) }
                .width(min: 70, ideal: 90)
            TableColumn(text(.weightShare), value: \.share) { NumberCell($0.shareText) }
                .width(min: 60, ideal: 90)
            TableColumn(text(.weightCompressed), value: \.compressedSize) { NumberCell($0.compressedText) }
                .width(min: 70, ideal: 90)
            TableColumn(text(.weightUncompressed), value: \.uncompressedSize) { NumberCell($0.uncompressedText) }
                .width(min: 70, ideal: 90)
            TableColumn(text(.weightParts), value: \.partCount) { NumberCell($0.partCountText) }
                .width(min: 40, ideal: 50)
        }
        .reportTableHeight(rows: rows.count)
    }
}

struct WeightSheetTable: View {
    let rows: [ReportSheetWeightRow]
    let text: ReportText
    @State private var order = [KeyPathComparator(\ReportSheetWeightRow.footprint, order: .reverse)]

    var body: some View {
        Table(rows.sorted(using: order), sortOrder: $order) {
            TableColumn(text(.weightSheet), value: \.name) { Text($0.name).help($0.name) }
                .width(min: 140, ideal: 260)
            TableColumn(text(.weightWeight), value: \.footprint) { NumberCell($0.footprintText) }
                .width(min: 70, ideal: 90)
            TableColumn(text(.weightUncompressed), value: \.uncompressedSize) { NumberCell($0.uncompressedText) }
                .width(min: 70, ideal: 90)
        }
        .reportTableHeight(rows: rows.count)
    }
}

/// The parts only this sheet leads to, the sheet itself included.
struct WeightSheetParts: View {
    let rows: [ReportSheetWeightRow]

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 10) {
            ForEach(rows) { row in
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.name).font(.callout.weight(.semibold))
                    ForEach(row.parts.indices, id: \.self) { index in
                        Text(row.parts[index])
                            .font(.callout)
                            .padding(.leading, 12)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct WeightPartTable: View {
    let rows: [ReportPartRow]
    let text: ReportText
    @State private var order = [KeyPathComparator(\ReportPartRow.footprint, order: .reverse)]

    var body: some View {
        Table(rows.sorted(using: order), sortOrder: $order) {
            TableColumn(text(.weightPart), value: \.part) { row in
                HStack(spacing: 6) {
                    Text(row.part).truncationMode(.middle).help(row.part)
                    if let note = row.orphanNote {
                        Text(note).foregroundStyle(.secondary).layoutPriority(1)
                    }
                }
            }
            .width(min: 140, ideal: 240)
            TableColumn(text(.weightCategory), value: \.categoryName) { Text($0.categoryName).help($0.categoryName) }
                .width(min: 90, ideal: 130)
            TableColumn(text(.weightWeight), value: \.footprint) { NumberCell($0.footprintText) }
                .width(min: 70, ideal: 90)
            TableColumn(text(.weightCompressed), value: \.compressedSize) { NumberCell($0.compressedText) }
                .width(min: 70, ideal: 90)
            TableColumn(text(.weightUncompressed), value: \.uncompressedSize) { NumberCell($0.uncompressedText) }
                .width(min: 70, ideal: 90)
        }
        .reportTableHeight(rows: rows.count)
    }
}

/// A number of a table: digits of one width.
struct NumberCell: View {
    private let value: String

    init(_ value: String) {
        self.value = value
    }

    var body: some View {
        Text(value).monospacedDigit()
    }
}

extension View {
    /// A table inside the scroll view of the page needs its own height: up to twelve rows are shown whole,
    /// a longer table scrolls by itself.
    func reportTableHeight(rows: Int) -> some View {
        frame(height: CGFloat(min(max(rows, 1), 12)) * 24 + 48)
    }
}
