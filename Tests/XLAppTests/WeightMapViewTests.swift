import SwiftUI
import Testing
import XLReport

@testable import XLApp

@MainActor @Suite struct WeightMapViewTests {
    @Test(arguments: ReportLanguage.allCases)
    func theWeightMapDrawsAndKeepsThePartsOfTheSheets(language: ReportLanguage) async throws {
        let result = try await RunnerService().run(AnalysisFixtures.url("A-01/pos_openpyxl_rich.xlsx")) { _ in }
        let screen = ReportPresenter(language: language).screen(result)
        let map = try #require(screen.weightMap?.content)
        let sheet = try #require(map.sheets.first)

        #expect(!sheet.parts.isEmpty)
        #expect(sheet.parts.allSatisfy { part in map.parts.contains { $0.part == part } })

        let renderer = ImageRenderer(
            content: WeightMapView(map: map, text: ReportText(language: language))
                .frame(width: WindowMetrics.minimumWidth))
        #expect((renderer.cgImage?.height ?? 0) > 0)
    }
}
