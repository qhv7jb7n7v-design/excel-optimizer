import SwiftUI
import XLReport

/// The content of the section "Images" (design 1.7 §2): the totals, the heaviest pictures, the groups of exact
/// duplicates and the external pictures.
struct ImagesView: View {
    let images: ReportImages
    let text: ReportText

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            ReportFactGrid(facts: images.facts)
            VStack(alignment: .leading, spacing: 8) {
                ReportSubheading(text.shared("md.a03.top"))
                if images.images.isEmpty {
                    Text(text.shared("md.a03.none"))
                } else {
                    AppKitBacked { ImageTable(rows: images.images, text: text) }
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                ReportSubheading(text(.imagesDuplicates))
                if images.duplicates.isEmpty {
                    Text(text.shared("md.a03.noDuplicates"))
                } else {
                    DuplicateGroupList(rows: images.duplicates, text: text)
                }
            }
            if !images.external.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ReportSubheading(text(.imagesExternal))
                    Text(text(.imagesNotLoaded))
                        .foregroundStyle(.secondary)
                    ExternalImageList(rows: images.external, text: text)
                }
            }
        }
    }
}

struct ImageTable: View {
    let rows: [ReportImageRow]
    let text: ReportText
    @State private var order = [KeyPathComparator(\ReportImageRow.footprint, order: .reverse)]

    var body: some View {
        Table(rows.sorted(using: order), sortOrder: $order) {
            TableColumn(text(.imagesPart), value: \.part) { Text($0.part).truncationMode(.middle).help($0.part) }
                .width(min: 120, ideal: 180)
            TableColumn(text(.imagesFormat), value: \.format) { Text($0.format).lineLimit(1) }
                .width(min: 52, ideal: 60)
            TableColumn(text(.imagesSize), value: \.footprint) { NumberCell($0.footprintText) }
                .width(min: 64, ideal: 76)
            TableColumn(text(.imagesPixels), value: \.pixelSortKey) { NumberCell($0.pixels).help($0.pixels) }
                .width(min: 90, ideal: 100)
            TableColumn(text(.imagesPpi), value: \.ppiSortKey) { NumberCell($0.ppiText).help($0.ppiText) }
                .width(min: 56, ideal: 64)
            TableColumn(text(.imagesUsedIn), value: \.usedInLine) { row in
                // the file name and the explanation stay whole, the full path is the tooltip
                Text(row.usedInShortLine).lineLimit(1).truncationMode(.middle).help(row.usedInLine)
            }
            .width(min: 170, ideal: 230)
        }
        .reportTableHeight(rows: rows.count)
    }
}

/// Every group is one picture stored more than once: its parts stand together.
struct DuplicateGroupList: View {
    let rows: [ReportDuplicateRow]
    let text: ReportText

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 8) {
            ForEach(rows) { group in
                GroupBox {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(group.parts.indices, id: \.self) { index in
                            Text(group.parts[index])
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Text("\(text(.imagesRedundant)): \(group.redundantText)")
                }
            }
        }
        .textSelection(.enabled)
    }
}

struct ExternalImageList: View {
    let rows: [ReportExternalImageRow]
    let text: ReportText

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 12) {
            ForEach(rows) { row in
                ReportFactGrid(facts: [
                    ReportFact(id: "target", label: text(.structureTarget), value: row.target),
                    ReportFact(id: "used", label: text(.imagesUsedIn), value: "\(row.source) (\(row.kinds))"),
                ])
                .accessibilityElement(children: .contain)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension ReportImageRow {
    // what is unknown sorts before the smallest value
    var pixelSortKey: Int64 { pixelCount ?? -1 }
    var ppiSortKey: Double { ppi ?? -1 }
    var usedInLine: String { usedIn.joined(separator: "; ") }
    /// "drawing1.xml (image on sheet)": the last component of every path, then the kind.
    var usedInShortLine: String {
        usedInPlaces.map { "\($0.path.split(separator: "/").last.map(String.init) ?? $0.path) (\($0.kind))" }
            .joined(separator: "; ")
    }
}
