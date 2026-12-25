import Testing
import XLModules

private struct QuietLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

@Suite struct ModuleCatalogTests {
    @Test func theCatalogRunsItsModules() async throws {
        let runner = AnalysisRunner(analyzers: ModuleCatalog.release01, limits: ReadLimits(), log: QuietLog())
        let result = try await runner.run(Fixtures.url("A-01/pos_shared_image.xlsx"))
        #expect(
            result.snapshot.modules.map(\.module.rawValue) == [
                "A-01", "A-02", "A-03", "A-04", "A-05", "A-06", "A-07", "A-08", "A-09", "GSHEET-001",
            ])
        #expect(result.snapshot.modules.allSatisfy { $0.status == .completed })
    }

    @Test func theCatalogOf03AddsTheRulesOfTheSheets() {
        #expect(
            ModuleCatalog.optimizers03.map(\.id.rawValue)
                == ["PKG-003", "META-001", "RANGE-001", "RANGE-002", "RANGE-003", "PKG-001"])
        let earlier = ModuleCatalog.optimizers02.map(\.id.rawValue)
        #expect(ModuleCatalog.optimizers03.map(\.id.rawValue).filter { !$0.hasPrefix("RANGE-") } == earlier)
    }

    @Test func theCatalogOf04AddsNamesAndLinks() {
        let modules = ModuleCatalog.optimizers04.map(\.id.rawValue)
        #expect(
            modules
                == ["PKG-003", "META-001", "NAME-001", "LINK-001", "RANGE-001", "RANGE-002", "RANGE-003", "PKG-001"])
        #expect(
            modules.filter { $0 != "NAME-001" && $0 != "LINK-001" } == ModuleCatalog.optimizers03.map(\.id.rawValue))
    }

    @Test func theCatalogOf05AddsTheStyles() {
        let modules = ModuleCatalog.optimizers05.map(\.id.rawValue)
        #expect(modules.contains("STYLE-003") && modules.contains("STYLE-002") && modules.last == "PKG-001")
        #expect(modules.filter { !$0.hasPrefix("STYLE-") } == ModuleCatalog.optimizers04.map(\.id.rawValue))
    }

    /// The support code of the three modules' tests reads every reference table.
    @Test func theReferenceTablesAreRead() throws {
        #expect(try expectations("A-01").count == 25)
        #expect(try expectations("A-02").count == 22)
        #expect(try expectations("A-03").count == 17)
    }

    @Test func aRejectedFileGivesNoOutput() async throws {
        let analyzed = try await analyze(
            Fixtures.url("A-01/neg_corrupted_cfb.xls"), with: WeightMapAnalyzer())
        #expect(analyzed.output == nil)
        #expect(findingNames(analyzed.gate.findings, of: "F-01") == ["formatRejected"])
    }

    @Test func aSyntheticPackageIsAccepted() async throws {
        let analyzed = try await withFile(zip(smallWorkbook()), extension: "xlsx") { url in
            try await analyze(url, with: StructureAnalyzer())
        }
        let context = try #require(analyzed.gate.context)
        #expect(context.sheets.entries.map(sheetName) == ["S"])
        #expect(analyzed.output != nil)
    }
}
