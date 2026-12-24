import SwiftUI
import Testing
import XLCore
import XLModules
import XLReport

@testable import XLApp

// Design 1.7 §6, T11: every state of the window in both languages and both themes. No pixel references:
// a state renders with a size, and the two themes do not give the same picture. `ImageRenderer` draws neither
// scroll views, split views nor tables, so the pages are drawn without them.

@MainActor private func pixels(_ view: some View, _ scheme: ColorScheme) -> Data? {
    guard let image = rendered(view.frame(width: WindowMetrics.minimumWidth), scheme), image.width > 0, image.height > 0
    else { return nil }
    return image.dataProvider?.data as Data?
}

@MainActor private func expectThemed(_ view: some View, sourceLocation: SourceLocation = #_sourceLocation) {
    let light = pixels(view, .light)
    let dark = pixels(view, .dark)
    #expect(light != nil && dark != nil, sourceLocation: sourceLocation)
    #expect(light != dark, "the theme changes nothing", sourceLocation: sourceLocation)
}

private let notices: [IntakeNotice] = [.folder, .notAFile, .analysisFailed]

private let modules = ["A-01", "A-02", "A-03"].map { ModuleID(rawValue: $0) }

/// Preflight running, every module running, and all of them done.
private func progressStates() -> [AnalysisProgress] {
    var progress = AnalysisProgress(fileName: "book.xlsx", fileSize: 1_234_567, modules: modules)
    var states = [progress]
    progress.apply(.preflightFinished(.supported))
    states.append(progress)
    for module in modules {
        progress.apply(.moduleFinished(module, .completed))
        states.append(progress)
    }
    return states
}

private let reportFiles = [
    "F-01/pos_xlsx_minimal.xlsx", "F-01/pos_xlsb_skeleton.xlsb", "F-01/neg_lo_encrypted.xlsx",
    "A-01/pos_openpyxl_rich.xlsx", "A-02/pos_external_links.xlsx", "A-03/pos_exact_duplicates.xlsx",
]

@MainActor @Suite(.serialized) struct RenderStateTests {
    @Test(arguments: ReportLanguage.allCases)
    func theEmptyWindowAndItsNotices(language: ReportLanguage) {
        let localizer = Localizer(language: language)
        for notice in [IntakeNotice?.none] + notices {
            for isTargeted in [false, true] {
                expectThemed(
                    IntakeEmptyView(
                        localizer: localizer, notice: notice, isTargeted: isTargeted, choose: {}, dismiss: {}
                    )
                    .frame(height: WindowMetrics.minimumHeight))
            }
        }
    }

    /// The promise and the button fit the smallest window: at its width the view needs no more than its height.
    @Test(arguments: ReportLanguage.allCases)
    func theEmptyWindowFitsTheSmallestWindow(language: ReportLanguage) throws {
        let localizer = Localizer(language: language)
        for notice in [IntakeNotice?.none] + notices {
            let view = IntakeEmptyView(localizer: localizer, notice: notice, choose: {}, dismiss: {})
                .frame(width: WindowMetrics.minimumWidth)
                .fixedSize(horizontal: false, vertical: true)
            let image = try #require(rendered(view))

            #expect(Double(image.height) <= WindowMetrics.minimumHeight)
        }
    }

    @Test(arguments: ReportLanguage.allCases)
    func everyStageOfARunningAnalysis(language: ReportLanguage) {
        for progress in progressStates() {
            expectThemed(
                IntakeProgressView(localizer: Localizer(language: language), progress: progress, cancel: {})
                    .frame(height: WindowMetrics.minimumHeight))
        }
    }

    @Test(arguments: ReportLanguage.allCases)
    func theBannerOfSeveralFiles(language: ReportLanguage) {
        let text = IntakeText(localizer: Localizer(language: language))
        expectThemed(IntakeBanner(text: text.openedFirst(of: 3)))
    }

    @Test(arguments: reportFiles, ReportLanguage.allCases)
    func everyPageOfAReport(path: String, language: ReportLanguage) async throws {
        let result = try await RunnerService().run(AnalysisFixtures.url(path)) { _ in }
        let screen = ReportPresenter(language: language).screen(result)
        let text = ReportText(language: language)

        if screen.verdict.isRefusal {
            expectThemed(ReportRefusalContent(screen: screen, text: text))
        } else {
            for section in screen.sections {
                expectThemed(ReportSectionContent(screen: screen, section: section, text: text))
            }
        }
    }

    @Test(arguments: ReportLanguage.allCases)
    func theLimitsAndConfirmationsOfAVerdict(language: ReportLanguage) {
        let policy = FormatPolicy(
            verdict: .spreadsheet, canAnalyze: true, writeScope: .none,
            writeBlockers: [.localHeaderMismatch], writeConfirmations: [.signedPackage])
        let verdict = VerdictPresentation(policy: policy, localizer: Localizer(language: language))

        #expect(!verdict.blockers.isEmpty && !verdict.confirmations.isEmpty)
        expectThemed(ReportLimits(verdict: verdict))
        expectThemed(ReportVerdictHeader(verdict: verdict, text: ReportText(language: language)))
    }

    /// A page of text keeps a readable line; a page with tables takes the whole window.
    @Test func theTablePagesAreNotCappedAtTheTextWidth() {
        #expect(ReportScreen.Section.overview.pageWidth == ReportPageWidth.text)
        #expect(ReportScreen.Section.findings.pageWidth == ReportPageWidth.text)
        for section in [ReportScreen.Section.weightMap, .structure, .images] {
            #expect(section.pageWidth == .infinity)
        }
    }
}
