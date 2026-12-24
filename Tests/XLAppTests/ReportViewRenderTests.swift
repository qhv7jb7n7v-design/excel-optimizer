import SwiftUI
import Testing
import XLCore
import XLModules
import XLReport

@testable import XLApp

// Design 1.7 §6: no pixel references; every verdict in both languages and both themes renders with a size.
// `ImageRenderer` does not draw a split view, a scroll view or a table, so the pages are drawn without them.

private let files = [
    "F-01/pos_xlsx_minimal.xlsx", "F-01/pos_xlsb_skeleton.xlsb", "F-01/pos_xlam_addin.xlam",
    "F-01/neg_lo_encrypted.xlsx", "F-01/neg_lo_xls_biff8.xls", "F-01/neg_random.xlsx",
    "F-01/neg_truncated_zip.xlsx", "F-01/neg_bzip2_method.xlsx",
]

@MainActor private func expectDrawn(_ view: some View, sourceLocation: SourceLocation = #_sourceLocation) {
    for scheme in [ColorScheme.light, .dark] {
        let image = rendered(view.frame(width: WindowMetrics.minimumWidth), scheme)
        #expect((image?.width ?? 0) > 0 && (image?.height ?? 0) > 0, sourceLocation: sourceLocation)
    }
}

@MainActor @Suite(.serialized) struct ReportViewRenderTests {
    @Test(arguments: files, ReportLanguage.allCases)
    func everyVerdictDraws(path: String, language: ReportLanguage) async throws {
        let result = try await RunnerService().run(AnalysisFixtures.url(path)) { _ in }
        let screen = ReportPresenter(language: language).screen(result)
        let text = ReportText(language: language)

        if screen.verdict.isRefusal {
            expectDrawn(ReportRefusalContent(screen: screen, text: text))
        } else {
            for section in screen.sections {
                expectDrawn(ReportSectionContent(screen: screen, section: section, text: text))
            }
        }
    }

    @Test(arguments: ReportLanguage.allCases)
    func findingsWithTheirDetailsDraw(language: ReportLanguage) async throws {
        let result = try await RunnerService().run(AnalysisFixtures.url("A-02/pos_sheet_states.xlsx")) { _ in }
        let screen = ReportPresenter(language: language).screen(result)
        let text = ReportText(language: language)
        let row = try #require(screen.findingGroups.first?.rows.first)

        expectDrawn(FindingDetails(finding: row, text: text))
    }

    @Test(arguments: ReportLanguage.allCases)
    func aFailedAndASkippedModuleDraw(language: ReportLanguage) {
        let words = LocalizedText(key: "module.status.skipped")
        let modules = [("A-01", ModuleStatus.skipped(words)), ("A-02", .failed(words))].map { id, status in
            ModuleResult(
                module: ModuleID(rawValue: id), schemaVersion: 1, status: status, report: nil, findings: [])
        }
        let result = AnalysisResult(
            snapshot: WorkbookSnapshot(
                format: FormatInfo(verdict: .spreadsheet),
                policy: FormatPolicy(verdict: .spreadsheet, canAnalyze: true, writeScope: .full),
                preflightFindings: [], modules: modules),
            file: FileFacts(name: SensitiveText(value: "book.xlsx", sensitivity: .userName), size: 1, sha256: nil))
        let screen = ReportPresenter(language: language).screen(result)
        let text = ReportText(language: language)

        #expect(screen.sections == [.overview, .findings, .weightMap, .structure])
        for section in screen.sections {
            expectDrawn(ReportSectionContent(screen: screen, section: section, text: text))
        }
    }

    @Test(arguments: ["PKG-003/pos_calcchain.xlsx", "GSHEET-001/pos_wont_open.xlsx"], ReportLanguage.allCases)
    func theOverviewWithItsActionDraws(path: String, language: ReportLanguage) async throws {
        let (session, found) = await openedSession(AnalysisFixtures.url(path))
        let model = try #require(found)
        await model.settle()
        let result = try await RunnerService().run(AnalysisFixtures.url(path)) { _ in }
        let screen = ReportPresenter(language: language).screen(result)
        let context = OptimizeContext(
            model: model, source: PlanSource(name: URL(filePath: path).lastPathComponent, size: 40_000))
        let page = ReportSectionContent(
            screen: screen, section: .overview, text: ReportText(language: language), optimize: context)

        expectDrawn(page.frame(height: WindowMetrics.minimumHeight, alignment: .top))
        _ = session
    }
}
