import SwiftUI
import XLCore
import XLReport

/// The section "Findings": plain words, the worst first; the technical side on disclosure.
struct FindingsList: View {
    let groups: [ReportFindingGroup]
    let text: ReportText

    var body: some View {
        ReportHeading(text(.sectionFindings))
        if groups.isEmpty {
            Text(text.shared("md.findings.none"))
                .foregroundStyle(.secondary)
        } else {
            FindingsGroups(groups: groups, text: text)
        }
    }
}

struct FindingsGroups: View {
    let groups: [ReportFindingGroup]
    let text: ReportText

    var body: some View {
        ForEach(groups) { group in
            VStack(alignment: .leading, spacing: 12) {
                ReportSubheading(group.title)
                ForEach(group.rows) { row in
                    FindingRow(finding: row, text: text)
                }
            }
        }
    }
}

struct FindingRow: View {
    let finding: ReportFindingRow
    let text: ReportText

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: finding.severity.symbol)
                .foregroundStyle(finding.severity.color)
                // one finding, so the singular: the group titles are plural
                .accessibilityLabel(text(finding.severity.spokenKey))
            VStack(alignment: .leading, spacing: 4) {
                Text(finding.message)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                DisclosureGroup(text(.details)) {
                    FindingDetails(finding: finding, text: text)
                }
                .foregroundStyle(.secondary)
            }
        }
    }
}

/// Code, module and objects.
struct FindingDetails: View {
    let finding: ReportFindingRow
    let text: ReportText

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 2) {
            fact(.findingsCode, finding.code)
            fact(.findingsModule, finding.module)
            if !finding.objects.isEmpty {
                Text(text(.findingsObjects) + ":")
                ForEach(finding.objects.indices, id: \.self) { index in
                    Text(finding.objects[index])
                        .padding(.leading, 12)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .font(.callout)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func fact(_ label: UIKey, _ value: String) -> some View {
        Text("\(text(label)): \(value)")
            .fixedSize(horizontal: false, vertical: true)
    }
}

extension Severity {
    var spokenKey: UIKey {
        switch self {
        case .error: .a11ySeverityError
        case .warning: .a11ySeverityWarning
        case .info: .a11ySeverityInfo
        }
    }

    var symbol: String {
        switch self {
        case .error: "xmark.octagon.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .info: "info.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .error: .red
        case .warning: .orange
        case .info: .secondary
        }
    }
}
