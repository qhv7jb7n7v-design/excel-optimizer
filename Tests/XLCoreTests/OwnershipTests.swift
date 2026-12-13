import Foundation
import Testing

@testable import XLCore

private func ownership(_ fixture: String) throws -> (PackageIndex, PartOwnership) {
    let limits = ReadLimits()
    let file = try ReadOnlyFile(url: Fixtures.url("A-01/\(fixture)"))
    let index = try ZipArchiveReader.read(file, limits: limits)
    let package = ZipPackage(
        file: file, index: index, limits: limits,
        budget: DecompressionBudget(limit: limits.maxTotalUncompressedBytes))
    let types = try PackageGraphBuilder.readContentTypes(package, limits: limits)
    let graph = PackageGraphBuilder.build(package, contentTypes: types, limits: limits)
    return (index, OwnershipBuilder.ownership(graph, parts: index.parts))
}

private func part(_ name: String) -> PartName { PartName(rawValue: name) }

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private func ownershipOf(_ parts: [PackagePart]) async throws -> PartOwnership {
    let result = try await withFile(zip(parts), extension: "xlsx") {
        await preflight($0, limits: ReadLimits(), log: SilentLog())
    }
    return try #require(result.context).ownership
}

@Suite struct OwnershipTests {
    @Test func aSharedImageBelongsToNoSheet() throws {
        let (_, result) = try ownership("pos_shared_image.xlsx")
        let first = part("/xl/worksheets/sheet1.xml")
        #expect(result.sharedBetweenSheets == [part("/xl/media/image1.png")])
        #expect(result.owner(of: first) == .sheet(first))
        #expect(result.parts(ownedBy: first).contains(part("/xl/drawings/drawing1.xml")))
        #expect(result.parts(ownedBy: first).contains(part("/xl/drawings/_rels/drawing1.xml.rels")))
        #expect(result.owner(of: part("/xl/workbook.xml")) == .workbook)
        #expect(result.owner(of: part("/[Content_Types].xml")) == .workbook)
        #expect(result.owner(of: part("/_rels/.rels")) == .workbook)
    }

    @Test func aPivotCacheBelongsToTheWorkbook() throws {
        let (_, result) = try ownership("pos_pivot_cache.xlsx")
        #expect(result.owner(of: part("/xl/pivotCache/pivotCacheDefinition1.xml")) == .workbook)
        #expect(result.owner(of: part("/xl/pivotCache/pivotCacheRecords1.xml")) == .workbook)
        guard case .sheet = result.owner(of: part("/xl/pivotTables/pivotTable1.xml")) else {
            Issue.record("the pivot table belongs to one sheet")
            return
        }
    }

    /// A second relationship to a sheet, of another type, gives the sheet to the workbook (as the reference).
    @Test func aSheetReachedByAnotherTypeBelongsToTheWorkbook() async throws {
        var parts = smallWorkbook()
        parts[3].data = Array(
            String(decoding: parts[3].data, as: UTF8.self)
                .replacing(
                    "</Relationships>",
                    with:
                        "<Relationship Id=\"r2\" Type=\"urn:other\" Target=\"worksheets/sheet1.xml\"/></Relationships>"
                ).utf8)
        let result = try await ownershipOf(parts)
        #expect(result.owner(of: part("/xl/worksheets/sheet1.xml")) == .workbook)
    }

    /// A known difference from the reference: two sheets that link each other keep their own parts.
    @Test func sheetsThatLinkEachOtherStayApart() async throws {
        var parts = smallWorkbook()
        let type = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet"
        func link(_ target: String, id: String) -> String {
            "<Relationship Id=\"\(id)\" Type=\"\(type)\" Target=\"\(target)\"/></Relationships>"
        }
        parts[3].data = Array(
            String(decoding: parts[3].data, as: UTF8.self)
                .replacing("</Relationships>", with: link("worksheets/sheet2.xml", id: "r2")).utf8)
        let empty = "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">"
        parts += [
            PackagePart("xl/worksheets/sheet2.xml", "<a/>"),
            PackagePart("xl/worksheets/_rels/sheet1.xml.rels", empty + link("sheet2.xml", id: "r")),
            PackagePart("xl/worksheets/_rels/sheet2.xml.rels", empty + link("sheet1.xml", id: "r")),
        ]
        let result = try await ownershipOf(parts)
        for name in ["/xl/worksheets/sheet1.xml", "/xl/worksheets/sheet2.xml"] {
            #expect(result.owner(of: part(name)) == .sheet(part(name)))
        }
    }

    @Test func anOrphanIsUnreachable() throws {
        let (index, result) = try ownership("pos_orphan_media.xlsx")
        #expect(result.owner(of: part("/xl/media/image9.png")) == .unreachable)
        #expect(index.parts.filter { result.owner(of: $0) == .unreachable } == [part("/xl/media/image9.png")])
    }
}
