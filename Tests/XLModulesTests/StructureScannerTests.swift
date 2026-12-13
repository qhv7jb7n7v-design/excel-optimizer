import Foundation
import Testing

@testable import XLModules

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

/// A fixture opened by the real Preflight.
struct OpenedFixture {
    let context: AnalysisContext
    let package: any ReadOnlyPackage

    init(_ name: String) async throws {
        let gate = await preflight(Fixtures.url("A-02/\(name)"), limits: ReadLimits(), log: SilentLog())
        context = try #require(gate.context)
        package = try #require(gate.package)
    }

    func part(_ name: String) throws(PartReadError) -> PartStream {
        try package.stream(PartName(rawValue: name))
    }
}

@Suite struct StructureScannerTests {
    @Test func definedNamesAreCounted() async throws {
        let fixture = try await OpenedFixture("pos_defined_names.xlsx")
        let scanned = try WorkbookScanner.scan(
            fixture.part("/xl/workbook.xml"), sheetCount: fixture.context.sheets.entries.count,
            limits: ReadLimits())
        #expect(
            scanned.value.definedNames
                == DefinedNameCounts(
                    total: 10, builtIn: 2, hidden: 1, local: 5, textContainsRefError: 2, duplicates: 1))
        #expect(scanned.value.localSheetIdsOutOfRange == 1)
        #expect(scanned.conformance == .transitional)
    }

    @Test func stylesAreCountedByChildren() async throws {
        let fixture = try await OpenedFixture("pos_styles_counts.xlsx")
        let scanned = try StylesCounter.scan(fixture.part("/xl/styles.xml"), limits: ReadLimits())
        #expect(
            scanned.value
                == StyleCounts(
                    numFmts: 0, fonts: 3, fills: 4, borders: 5, cellStyleXfs: 6, cellXfs: 7, dxfs: 9,
                    cellStylesBuiltIn: 2, cellStylesCustom: 3, tableStylesCustom: 2,
                    declaredCountMismatches: ["cellXfs"]))
    }

    @Test func markupCompatibilityTakesTheFallback() throws {
        let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
        let mc = "http://schemas.openxmlformats.org/markup-compatibility/2006"
        let xml =
            "<styleSheet xmlns=\"\(main)\" xmlns:mc=\"\(mc)\"><mc:AlternateContent>"
            + "<mc:Choice Requires=\"x\"><fonts><font/><font/></fonts></mc:Choice>"
            + "<mc:Fallback><fonts><font/></fonts></mc:Fallback></mc:AlternateContent>"
            + "<fills><fill/></fills></styleSheet>"
        let scanned = try StylesCounter.scan(MemoryByteSource(Array(xml.utf8)), limits: ReadLimits())
        #expect(scanned.value.fonts == 1)
        #expect(scanned.value.fills == 1)
    }

    @Test func sheetHeadsGiveCodeNamesAndDimensions() async throws {
        let fixture = try await OpenedFixture("pos_sheet_kinds.xlsm")
        var heads: [SheetHeadScanner.Head] = []
        for entry in fixture.context.sheets.entries where entry.kind == .worksheet || entry.kind == .macrosheet {
            let part = try #require(entry.part)
            heads.append(try SheetHeadScanner.scan(fixture.package.stream(part), limits: ReadLimits()).value)
        }
        #expect(heads.first?.codeName == "Sheet1Code")
        #expect(heads.contains(SheetHeadScanner.Head(codeName: "MacroCode", dimension: "A1:A3")))
    }

    /// Design 1.6 §6, criterion 3: no more than the chunk that holds `<sheetData>` is inflated.
    @Test func aLargeSheetIsReadOnlyUpToItsData() async throws {
        let fixture = try await OpenedFixture("pos_large_dimension.xlsx")
        let stream = try fixture.package.prefix(
            PartName(rawValue: "/xl/worksheets/sheet1.xml"), upTo: ReadLimits().defaultPrefixBytes)
        let head = try SheetHeadScanner.scan(stream, limits: ReadLimits()).value
        #expect(head == SheetHeadScanner.Head(codeName: "BigCode", dimension: "A1:XFD1048576"))
        #expect(stream.produced <= 64 * 1024)
    }

    @Test(arguments: [
        ("A1", false), ("A1:B2", false), ("A1:XFD1048576", true), ("A1:XFD3", true), ("$A$1:$B$1048576", true),
        ("A1:A10485760", false), ("", false),
    ])
    func largeDimensions(ref: String, isLarge: Bool) {
        #expect(SheetHeadScanner.isLarge(ref) == isLarge)
    }

    @Test(arguments: [("neg_vba_not_cfb.xlsm", false), ("pos_sheet_kinds.xlsm", true)])
    func theVBASignatureIsChecked(fixtureName: String, isCompoundFile: Bool) async throws {
        let fixture = try await OpenedFixture(fixtureName)
        let stream = try fixture.package.prefix(
            PartName(rawValue: "/xl/vbaProject.bin"), upTo: VBASignature.length)
        #expect(try VBASignature.isCompoundFile(stream) == isCompoundFile)
    }
}
