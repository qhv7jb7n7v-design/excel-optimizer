import SwiftUI
import XLReport

/// File, verdict with its limits, counts of findings and the heaviest categories.
struct ReportOverview: View {
    let screen: ReportScreen
    let text: ReportText

    var body: some View {
        ReportHeading(text(.sectionOverview))
        ReportVerdictHeader(verdict: screen.verdict)
        ReportLimits(verdict: screen.verdict)
        ReportFileFacts(file: screen.file, text: text)

        VStack(alignment: .leading, spacing: 6) {
            ReportSubheading(text(.sectionFindings))
            Text(screen.findingsSummary)
        }

        if !screen.heaviest.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ReportSubheading(text(.overviewHeaviest))
                Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 4) {
                    ForEach(screen.heaviest) { category in
                        GridRow {
                            Text(category.name)
                            Text(category.footprintText)
                                .monospacedDigit()
                                .gridColumnAlignment(.trailing)
                            Text(category.shareText)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .gridColumnAlignment(.trailing)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        }
    }
}

/// Symbol and words: the colour only repeats them.
struct ReportVerdictHeader: View {
    let verdict: VerdictPresentation

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: verdict.symbol)
                .foregroundStyle(verdict.tone.color)
                .accessibilityHidden(true)  // the title says the same
            Text(verdict.title)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.title2.weight(.semibold))
    }
}

/// Why writing is off and what has to be confirmed; nothing for a file without limits.
struct ReportLimits: View {
    let verdict: VerdictPresentation

    var body: some View {
        if let title = verdict.blockersTitle {
            banner(title, verdict.blockers)
        }
        if let title = verdict.confirmationsTitle {
            banner(title, verdict.confirmations)
        }
    }

    private func banner(_ title: String, _ lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: "exclamationmark.circle")
                .font(.headline)
            ForEach(lines, id: \.self) { line in
                Text(line)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
    }
}

/// Name, size and type; the SHA-256 on disclosure.
struct ReportFileFacts: View {
    let file: ReportFileSummary
    let text: ReportText

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(file.nameLine)
            Text(file.sizeLine)
            if let type = file.typeLine { Text(type) }
            if let strict = file.strictNote { Text(strict) }
            if let signed = file.signedNote { Label(signed, systemImage: "signature") }
            DisclosureGroup(text(.details)) {
                Text(file.sha256Line)
                    .font(.callout.monospaced())
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .textSelection(.enabled)
    }
}
