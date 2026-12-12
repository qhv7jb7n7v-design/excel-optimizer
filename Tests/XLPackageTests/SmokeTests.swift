import Testing
import XLPackage

@Suite struct PackageSmokeTests {
    @Test func systemLibrariesLink() {
        NativeLibraries.checkLibXML2()
        #expect(!NativeLibraries.zlibVersion.isEmpty)
    }

    @Test func budgetStopsAtLimit() {
        let budget = DecompressionBudget(limit: 10)
        #expect(budget.consume(10))
        #expect(!budget.consume(1))
    }
}
