import SwiftUI
import XLReport

/// A section of one module: its status when it did not complete, its findings, then its content.
struct ReportModuleSection<Content: Sendable, Body: View>: View {
    let module: ReportModule<Content>
    let text: ReportText
    let content: (Content) -> Body

    init(module: ReportModule<Content>, text: ReportText, @ViewBuilder content: @escaping (Content) -> Body) {
        self.module = module
        self.text = text
        self.content = content
    }

    var body: some View {
        ReportHeading(module.title)
        switch module.outcome {
        case .completed:
            EmptyView()
        case .failed(let words):
            status(words, symbol: "xmark.octagon", color: .red)
        case .skipped(let words):
            status(words, symbol: "minus.circle", color: .secondary)
        }
        ForEach(module.findings) { finding in
            FindingRow(finding: finding, text: text)
        }
        if let value = module.content {
            content(value)
        }
    }

    private func status(_ words: String, symbol: String, color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(color)
                .accessibilityHidden(true)
            Text(words)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.headline)
    }
}

/// Stands where the tables of 1.7 T9 will be.
struct ReportSectionPlaceholder: View {
    let text: ReportText

    var body: some View {
        Text(text(.reportSectionPending))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
