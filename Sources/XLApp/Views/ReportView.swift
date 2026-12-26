import SwiftUI
import XLReport

/// The report of one file (design 1.7 §2): sections in a sidebar, or an explanation for a refused file.
public struct ReportView: View {
    private let screen: ReportScreen
    private let text: ReportText
    private let optimize: OptimizeContext?
    private let repair: RepairContext?
    private let adaptation: RepairContext?
    @State private var selection: ReportScreen.Section? = .overview

    init(
        screen: ReportScreen, language: ReportLanguage, optimize: OptimizeContext? = nil, repair: RepairContext? = nil,
        adaptation: RepairContext? = nil
    ) {
        self.screen = screen
        self.repair = repair
        self.adaptation = adaptation
        self.optimize = optimize
        text = ReportText(language: language)
    }

    public var body: some View {
        content
            .navigationTitle(screen.file.name)
            // not in `init`: there the report would follow every step of the write
            .onAppear {
                guard let model = optimize?.model else { return }
                // a corrected workbook is still to be saved
                if Self.isAboutCopy(model.phase.stage) || model.repaired != nil { selection = .optimize }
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
        screen.sections(withOptimization: optimize != nil || repair != nil)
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
                        screen: screen, section: section, text: text, optimize: optimize, repair: repair,
                        adaptation: adaptation,
                        goTo: { selection = $0 })
                }
                .id(section)  // every section starts at its top
            }
            // ⇧⌘O and ⌘S show the section of the optimization
            .focusedSceneValue(
                \.reportGoTo, optimize == nil && repair == nil ? nil : ReportGoToAction { selection = $0 })
        }
    }
}

/// What the detail column shows, without the scrolling around it: the render tests draw this.
struct ReportSectionContent: View {
    let screen: ReportScreen
    let section: ReportScreen.Section
    let text: ReportText
    var optimize: OptimizeContext?
    var repair: RepairContext?
    var adaptation: RepairContext?
    var goTo: (ReportScreen.Section) -> Void = { _ in }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch section {
            case .overview:
                ReportOverview(screen: screen, text: text, optimize: optimize, repair: repair, goTo: goTo)
            case .findings:
                ProblemsView(
                    topics: screen.problems, notes: screen.noteGroups, text: text, repair: repair,
                    adaptation: adaptation)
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
                if let optimize {
                    OptimizeSection(context: optimize, text: text)
                } else if let repair {
                    ReportHeading(text(.optimizeSection))
                    RepairOffer(context: repair, text: text, lead: .first)
                }
            }
        }
        .reportPage(maxWidth: section.pageWidth)
    }
}
