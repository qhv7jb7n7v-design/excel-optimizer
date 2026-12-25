import SwiftUI
import XLReport

/// The report of one file (design 1.7 §2): sections in a sidebar, or an explanation for a refused file.
public struct ReportView: View {
    private let screen: ReportScreen
    private let text: ReportText
    private let optimize: OptimizeContext?
    @State private var selection: ReportScreen.Section? = .overview

    init(screen: ReportScreen, language: ReportLanguage, optimize: OptimizeContext? = nil) {
        self.screen = screen
        self.optimize = optimize
        text = ReportText(language: language)
    }

    public var body: some View {
        content
            .navigationTitle(screen.file.name)
            // not in `init`: there the report would follow every step of the write
            .onAppear {
                if let model = optimize?.model, Self.isAboutCopy(model.phase.stage) { selection = .optimize }
            }
    }

    /// The report that opens on a copy, being written or done, opens at it: the switch from the simple view.
    static func isAboutCopy(_ stage: OptimizeStage) -> Bool {
        switch stage {
        case .writing, .result, .nothingToOptimize, .failed: true
        case .loading, .unavailable, .plan, .confirming, .choosingTarget: false
        }
    }

    private var sections: [ReportScreen.Section] {
        screen.sections(withOptimization: optimize != nil)
    }

    @ViewBuilder private var content: some View {
        if screen.verdict.isRefusal {
            ScrollView {
                ReportRefusalContent(screen: screen, text: text)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .contentShape(Rectangle())
                    .passesDroppedFiles()
            }
            .passesDroppedFiles()
        } else {
            NavigationSplitView {
                List(sections, selection: $selection) { section in
                    Label(text(section.titleKey), systemImage: section.symbol)
                        .tag(section)
                }
                .navigationSplitViewColumnWidth(min: 160, ideal: 190, max: 280)
            } detail: {
                let section = selection ?? .overview
                ScrollView {
                    ReportSectionContent(
                        screen: screen, section: section, text: text, optimize: optimize, goTo: { selection = $0 })
                }
                .id(section)  // every section starts at its top
            }
            // ⇧⌘O and ⌘S show the section of the optimization
            .focusedSceneValue(
                \.reportGoTo, optimize == nil ? nil : ReportGoToAction { selection = $0 })
        }
    }
}

/// What the detail column shows, without the scrolling around it: the render tests draw this.
struct ReportSectionContent: View {
    let screen: ReportScreen
    let section: ReportScreen.Section
    let text: ReportText
    var optimize: OptimizeContext?
    var goTo: (ReportScreen.Section) -> Void = { _ in }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch section {
            case .overview:
                ReportOverview(screen: screen, text: text, optimize: optimize, goTo: goTo)
            case .findings:
                ProblemsView(topics: screen.problems, notes: screen.noteGroups, text: text)
            case .weightMap:
                if let module = screen.weightMap {
                    ReportModuleSection(module: module, text: text) { WeightMapView(map: $0, text: text) }
                }
            case .structure:
                if let module = screen.structure {
                    ReportModuleSection(module: module, text: text) { StructureView(structure: $0, text: text) }
                }
            case .images:
                if let module = screen.images {
                    ReportModuleSection(module: module, text: text) { ImagesView(images: $0, text: text) }
                }
            case .styles:
                if let module = screen.styles {
                    ReportModuleSection(module: module, text: text) { StylesView(styles: $0, text: text) }
                }
            case .optimize:
                if let optimize { OptimizeSection(context: optimize, text: text) }
            }
        }
        .reportPage(maxWidth: section.pageWidth)
    }
}
