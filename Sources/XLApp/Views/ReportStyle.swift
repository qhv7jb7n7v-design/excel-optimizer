import SwiftUI
import XLCore
import XLReport

/// The words of the report screens in the language of the app.
struct ReportText: Sendable {
    let localizer: Localizer

    init(language: ReportLanguage) {
        localizer = Localizer(language: language)
    }

    func callAsFunction(_ key: UIKey) -> String {
        localizer.string(key.rawValue)
    }

    /// Our words that the screen shares with the Markdown report.
    func shared(_ key: String) -> String {
        localizer.string(key)
    }
}

extension ReportScreen.Section {
    var titleKey: UIKey {
        switch self {
        case .overview: .sectionOverview
        case .findings: .sectionFindings
        case .weightMap: .sectionWeightMap
        case .structure: .sectionStructure
        case .images: .sectionImages
        case .styles: .sectionStyles
        case .optimize: .optimizeSection
        }
    }

    var symbol: String {
        switch self {
        case .overview: "doc.text.magnifyingglass"
        case .findings: "list.bullet.rectangle"
        case .weightMap: "chart.bar"
        case .structure: "tablecells"
        case .images: "photo"
        case .styles: "paintbrush"
        case .optimize: "wand.and.stars"
        }
    }
}

extension VerdictPresentation.Tone {
    var color: Color {
        switch self {
        case .good: .green
        case .caution: .orange
        case .problem: .red
        }
    }
}

struct ReportHeading: View {
    let title: String

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(.title.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
    }
}

struct ReportSubheading: View {
    let title: String

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(.headline)
            .accessibilityAddTraits(.isHeader)
    }
}

extension ReportScreen.Section {
    /// How wide the page may grow. A page of text keeps a readable line; the tables of the module sections
    /// take the whole window, or their last columns would be cut off in a wide one.
    var pageWidth: CGFloat {
        switch self {
        case .overview, .findings, .styles, .optimize: ReportPageWidth.text
        case .weightMap, .structure, .images: .infinity
        }
    }
}

enum ReportPageWidth {
    static let text: CGFloat = 760
}

extension View {
    /// The margins of a page of the report and its largest width.
    func reportPage(maxWidth: CGFloat = ReportPageWidth.text) -> some View {
        frame(maxWidth: maxWidth, alignment: .leading)
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
