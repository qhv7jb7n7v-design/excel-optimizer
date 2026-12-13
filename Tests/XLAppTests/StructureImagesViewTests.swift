import SwiftUI
import Testing
import XLReport

@testable import XLApp

@MainActor @Suite struct StructureImagesViewTests {
    private func screen(_ path: String, _ language: ReportLanguage) async throws -> ReportScreen {
        let result = try await RunnerService().run(AnalysisFixtures.url(path)) { _ in }
        return ReportPresenter(language: language).screen(result)
    }

    private func height(_ view: some View) -> Int {
        ImageRenderer(content: view.frame(width: WindowMetrics.minimumWidth)).cgImage?.height ?? 0
    }

    @Test(arguments: ReportLanguage.allCases)
    func theStructureDrawsAndNamesThePartOfEverySheet(language: ReportLanguage) async throws {
        let screen = try await screen("A-02/pos_external_links.xlsx", language)
        let structure = try #require(screen.structure?.content)

        #expect(structure.sheets.allSatisfy { $0.part.hasPrefix("/xl/") })
        #expect(!structure.externalLinks.isEmpty)
        #expect(height(StructureView(structure: structure, text: ReportText(language: language))) > 0)
    }

    @Test(arguments: ["A-03/pos_exact_duplicates.xlsx", "A-03/pos_external_link.xlsx"], ReportLanguage.allCases)
    func theImagesDraw(path: String, language: ReportLanguage) async throws {
        let images = try #require(try await screen(path, language).images?.content)

        #expect(!images.duplicates.isEmpty || !images.external.isEmpty)
        #expect(images.duplicates.allSatisfy { $0.parts.count > 1 })
        #expect(height(ImagesView(images: images, text: ReportText(language: language))) > 0)
    }
}
