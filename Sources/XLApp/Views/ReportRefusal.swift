import SwiftUI
import XLReport

/// A refused file: what is wrong, what to do, and the findings on disclosure.
struct ReportRefusalContent: View {
    let screen: ReportScreen
    let text: ReportText

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ReportVerdictHeader(verdict: screen.verdict, text: text)
            if let advice = screen.verdict.advice {
                Text(advice)
                    .font(.body)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ReportFileFacts(file: screen.file, text: text)
            if !screen.findingGroups.isEmpty {
                DisclosureGroup(text(.sectionFindings)) {
                    VStack(alignment: .leading, spacing: 16) {
                        Text(screen.findingsSummary)
                            .foregroundStyle(.secondary)
                        FindingsGroups(groups: screen.findingGroups, text: text)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 8)
                }
            }
        }
        .reportPage()
    }
}
