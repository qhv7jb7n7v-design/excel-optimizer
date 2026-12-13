import Foundation
import Testing

@testable import XLModules

// Packages with many elements that each name a relationship: the time must grow with their number, not with
// its square, and a cancelled analysis must stop. The thresholds are generous, for a debug build in CI.

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private let main = "http://schemas.openxmlformats.org/"
private let office = "\(main)officeDocument/2006/relationships/"
private let count = 50_000

private func relationships(_ items: [String]) -> String {
    "<Relationships xmlns=\"\(main)package/2006/relationships\">\(items.joined())</Relationships>"
}

private func relationship(_ id: String, _ type: String, _ target: String, external: Bool = false) -> String {
    "<Relationship Id=\"\(id)\" Type=\"\(office)\(type)\" Target=\"\(target)\""
        + (external ? " TargetMode=\"External\"/>" : "/>")
}

private func links(_ count: Int) -> [String] {
    (0..<count).map { relationship("x\($0)", "hyperlink", "http://e.invalid/", external: true) }
}

private func replacing(_ parts: [PackagePart], _ added: [PackagePart]) -> [PackagePart] {
    parts.filter { part in !added.contains { $0.name == part.name } } + added
}

private func workbook(sheets: String, body: String) -> String {
    "<workbook xmlns=\"\(main)spreadsheetml/2006/main\" xmlns:r=\"\(office.dropLast())\">"
        + "<sheets>\(sheets)</sheets>\(body)</workbook>"
}

/// `pivotCache` and `externalReference` elements beside as many relationships of the main part.
private func referencingWorkbook() -> [UInt8] {
    let body =
        "<pivotCaches>" + String(repeating: "<pivotCache cacheId=\"1\" r:id=\"x0\"/>", count: count)
        + "</pivotCaches><externalReferences>"
        + String(repeating: "<externalReference r:id=\"x0\"/>", count: count) + "</externalReferences>"
    return zip(
        replacing(
            smallWorkbook(workbook: workbook(sheets: "<sheet name=\"S\" sheetId=\"1\" r:id=\"r1\"/>", body: body)),
            [
                PackagePart(
                    "xl/_rels/workbook.xml.rels",
                    relationships([relationship("r1", "worksheet", "worksheets/sheet1.xml")] + links(count)))
            ]))
}

private func timed<A: Analyzer>(_ bytes: [UInt8], with analyzer: A) async throws -> (A.Report, Duration) {
    try await withFile(bytes, extension: "xlsx") { url in
        let gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
        let context = try #require(gate.context)
        let package = try #require(gate.package)
        let start = ContinuousClock.now
        let output = try await analyzer.analyze(package, context: context)
        return (output.report, ContinuousClock.now - start)
    }
}

@Suite(.serialized) struct AnalyzerLoadTests {
    @Test func manyReferencesOfTheWorkbookTakeLinearTime() async throws {
        let (_, time) = try await timed(referencingWorkbook(), with: StructureAnalyzer())
        #expect(time < timeLimit(10))
    }

    @Test func manySheetsOfOnePartTakeLinearTime() async throws {
        let sheets = 10_000
        let list = (0..<sheets).map { "<sheet name=\"S\($0)\" sheetId=\"\($0 + 1)\" r:id=\"s\($0)\"/>" }.joined()
        let rels = (0..<sheets).map { relationship("s\($0)", "worksheet", "worksheets/sheet1.xml") }
        let tables = (0..<sheets).map { relationship("t\($0)", "table", "../tables/t\($0).xml") }
        let parts = replacing(
            smallWorkbook(workbook: workbook(sheets: list, body: "")),
            [
                PackagePart("xl/_rels/workbook.xml.rels", relationships(rels)),
                PackagePart("xl/worksheets/_rels/sheet1.xml.rels", relationships(tables)),
            ])
        let (report, time) = try await timed(zip(parts), with: StructureAnalyzer())
        #expect(report.sheets.count == sheets)
        // the objects of a part are listed under the first entry that leads to it
        #expect(report.sheets.first?.part != nil)
        #expect(report.sheets.dropFirst().allSatisfy { $0.tables.isEmpty })
        #expect(time < timeLimit(10))
    }

    @Test func manyHeaderReferencesTakeLinearTime() async throws {
        let sheet =
            "<worksheet xmlns=\"\(main)spreadsheetml/2006/main\" xmlns:r=\"\(office.dropLast())\">"
            + String(repeating: "<legacyDrawingHF r:id=\"v1\"/>", count: count) + "</worksheet>"
        let vml =
            "<xml xmlns:v=\"urn:schemas-microsoft-com:vml\" xmlns:o=\"urn:schemas-microsoft-com:office:office\">"
            + "<v:shape id=\"X\"><v:imagedata o:relid=\"i1\"/></v:shape></xml>"
        let sheetLinks = [relationship("v1", "vmlDrawing", "../drawings/vmlDrawing1.vml")] + links(count)
        let parts = replacing(
            smallWorkbook(sheet: sheet),
            [
                PackagePart("xl/worksheets/_rels/sheet1.xml.rels", relationships(sheetLinks)),
                PackagePart("xl/drawings/vmlDrawing1.vml", vml),
                PackagePart(
                    "xl/drawings/_rels/vmlDrawing1.vml.rels",
                    relationships([relationship("i1", "image", "../media/image1.png")])),
                PackagePart("xl/media/image1.png", bytes: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
            ])
        let (report, time) = try await timed(zip(parts), with: ImagesAnalyzer())
        #expect(report.images.flatMap(\.usages).map(\.kind) == [.headerFooter])
        #expect(time < timeLimit(10))
    }

    @Test func aCancelledAnalysisOfManyReferencesStops() async throws {
        try await withFile(referencingWorkbook(), extension: "xlsx") { url in
            let gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
            let context = try #require(gate.context)
            let package = try #require(gate.package)
            let task = Task { try await StructureAnalyzer().analyze(package, context: context) }
            try await Task.sleep(for: .milliseconds(30))
            let start = ContinuousClock.now
            task.cancel()
            await #expect(throws: CancellationError.self) { _ = try await task.value }
            #expect(ContinuousClock.now - start < timeLimit(1))
        }
    }
}
