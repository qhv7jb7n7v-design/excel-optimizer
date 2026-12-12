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

    @Test func anOrphanIsUnreachable() throws {
        let (index, result) = try ownership("pos_orphan_media.xlsx")
        #expect(result.owner(of: part("/xl/media/image9.png")) == .unreachable)
        #expect(index.parts.filter { result.owner(of: $0) == .unreachable } == [part("/xl/media/image9.png")])
    }
}
