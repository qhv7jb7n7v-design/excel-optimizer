import Foundation
import Testing

@testable import XLPackage

private func graph(of url: URL) throws -> (PackageIndex, PackageGraph) {
    let limits = ReadLimits()
    let file = try ReadOnlyFile(url: url)
    let index = try ZipArchiveReader.read(file, limits: limits)
    let package = ZipPackage(
        file: file, index: index, limits: limits,
        budget: DecompressionBudget(limit: limits.maxTotalUncompressedBytes))
    let types = try PackageGraphBuilder.readContentTypes(package, limits: limits)
    return (index, PackageGraphBuilder.build(package, contentTypes: types, limits: limits))
}

private struct ExpectedRow: Decodable {
    let findings: [String]?
    let orphans: [String]?
}

private let expectedRows: [String: ExpectedRow] = {
    guard let data = try? Data(contentsOf: Fixtures.url("A-01/expected.json")) else { return [:] }
    return (try? JSONDecoder().decode([String: ExpectedRow].self, from: data)) ?? [:]
}()

private let graphFixtures = expectedRows.keys.sorted().filter { $0.hasPrefix("pos_") }

@Suite struct PackageGraphTests {
    @Test func theExpectationsAreRead() {
        #expect(graphFixtures.count == 22)
    }

    /// The graph findings of the A-01 reference.
    @Test(arguments: graphFixtures)
    func matchesTheReference(name: String) throws {
        let (_, graph) = try graph(of: Fixtures.url("A-01/\(name)"))
        let row = try #require(expectedRows[name])
        let expected = Set(row.findings ?? [])
        #expect(!graph.orphans.isEmpty == expected.contains("orphanPart"))
        #expect(!graph.brokenRelationships.isEmpty == expected.contains("brokenRelationship"))
        #expect(!graph.partsWithoutContentType.isEmpty == expected.contains("noContentType"))
        #expect(!graph.contentTypes.overridesWithoutPart.isEmpty == expected.contains("overrideWithoutPart"))
        if let orphans = row.orphans { #expect(graph.orphans.map(\.rawValue) == orphans) }
        #expect(graph.unreadableRelationshipParts.isEmpty)
    }

    @Test func liveRelationshipPartsAndSharedImage() throws {
        let (index, graph) = try graph(of: Fixtures.url("A-01/pos_shared_image.xlsx"))
        #expect(index.parts.allSatisfy { graph.isReachable($0) })
        #expect(graph.incoming(to: PartName(rawValue: "/xl/media/image1.png")).count == 2)
        #expect(graph.relationships(from: nil).contains { $0.kind == .officeDocument })
    }

    @Test func aDrawingHyperlinkInsideTheWorkbookIsNotAPart() throws {
        let (_, graph) = try graph(of: Fixtures.url("A-01/pos_hyperlink_fragment.xlsx"))
        #expect(graph.relationships.contains { $0.target == .fragment })
        #expect(graph.brokenRelationships.isEmpty)
    }

    private let types = contentTypesXML("<Default Extension=\"xml\" ContentType=\"application/xml\"/>")

    private func built(
        _ parts: [(String, String)], limits: ReadLimits = ReadLimits()
    ) throws -> PackageGraph {
        try withPackage([("[Content_Types].xml", types)] + parts) { package in
            let types = try PackageGraphBuilder.readContentTypes(package, limits: ReadLimits())
            return PackageGraphBuilder.build(package, contentTypes: types, limits: limits)
        }
    }

    @Test func orphanRelationshipsAndRepeatedIds() throws {
        let graph = try built([
            ("_rels/.rels", relationshipsXML([("r1", "officeDocument", "a.xml")])),
            ("A.xml", "<a/>"),
            ("_rels/a.xml.rels", relationshipsXML([("x", "image", "b.xml"), ("x", "image", "c.xml")])),
            ("b.xml", "<a/>"), ("c.xml", "<a/>"), ("lost.xml", "<a/>"),
            ("_rels/lost.xml.rels", relationshipsXML([("r", "image", "lost2.xml")])),
            ("lost2.xml", "<a/>"),
        ])
        #expect(graph.orphans.map(\.rawValue) == ["/_rels/lost.xml.rels", "/lost.xml", "/lost2.xml"])
        let main = PartName(rawValue: "/A.xml")  // spelled as the ZIP entry
        #expect(graph.relationships(from: main).count == 2)
        #expect(graph.relationship(from: main, id: "x") == nil)
        #expect(graph.duplicateRelationshipIds.map(\.target) == [.part(PartName(rawValue: "/c.xml"))])
        #expect(graph.partsWithoutContentType.map(\.rawValue).allSatisfy { $0.hasSuffix(".rels") })
    }

    /// "é" composed, decomposed, composed: canonically equal, different ids.
    @Test func idsAreComparedByTheirBytes() throws {
        let (composed, decomposed) = ("\u{E9}", "e\u{301}")
        let graph = try built([
            (
                "_rels/.rels",
                relationshipsXML([
                    (composed, "image", "a.xml"), (decomposed, "image", "b.xml"), (composed, "image", "c.xml"),
                ])
            ),
            ("a.xml", "<a/>"), ("b.xml", "<a/>"), ("c.xml", "<a/>"),
        ])
        #expect(graph.duplicateRelationshipIds.map(\.target) == [.part(PartName(rawValue: "/c.xml"))])
        #expect(graph.relationship(from: nil, id: decomposed)?.target == .part(PartName(rawValue: "/b.xml")))
    }

    @Test func aRelationshipIsFoundByIdAmongThousands() throws {
        let links = (0..<20_000).map { ("r\($0)", "image", "p\($0).xml") }
        let graph = try built([("_rels/.rels", relationshipsXML(links + [("r7", "image", "again.xml")]))])
        let start = ContinuousClock.now
        for index in 0..<20_000 where index != 7 {
            #expect(graph.relationship(from: nil, id: "r\(index)") != nil)
        }
        #expect(graph.relationship(from: nil, id: "r7") == nil)
        #expect(graph.relationship(from: nil, id: "r20000") == nil)
        #expect(graph.relationship(from: PartName(rawValue: "/none.xml"), id: "r1") == nil)
        #expect(ContinuousClock.now - start < timeLimit(5))
    }

    /// As Excel does with a sheet (checked 25.12.2026, O-7): it does not open such a workbook.
    @Test func aPercentEncodedTargetIsNotDecoded() throws {
        let graph = try built([
            ("_rels/.rels", relationshipsXML([("r", "image", "image%201.xml")])),
            ("image 1.xml", "<a/>"),
        ])
        #expect(graph.brokenRelationships.map(\.target) == [.missingPart(PartName(rawValue: "/image%201.xml"))])
        #expect(graph.orphans.map(\.rawValue) == ["/image 1.xml"])
    }

    @Test func anUnreadableRelationshipPartIsListedAndTheWalkGoesOn() throws {
        let graph = try built([
            ("_rels/.rels", relationshipsXML([("r1", "image", "a.xml"), ("r2", "image", "b.xml")])),
            ("a.xml", "<a/>"), ("_rels/a.xml.rels", "<broken"),
            ("b.xml", "<a/>"), ("_rels/b.xml.rels", relationshipsXML([("r", "image", "c.xml")])),
            ("c.xml", "<a/>"),
        ])
        #expect(graph.unreadableRelationshipParts.map(\.part.rawValue) == ["/_rels/a.xml.rels"])
        #expect(graph.isReachable(PartName(rawValue: "/c.xml")))
        #expect(graph.orphans.isEmpty)
    }

    @Test func theTotalSizeOfRelationshipPartsIsBounded() throws {
        let chain = (1...20).map { index in
            (
                "_rels/p\(index).xml.rels",
                relationshipsXML([("r", "image", "p\(index + 1).xml")])
            )
        }
        let parts = (1...21).map { ("p\($0).xml", "<a/>") }
        var limits = ReadLimits()
        limits.maxMetadataPartBytes = 500  // 8 × 500 in all
        let graph = try built(
            [("_rels/.rels", relationshipsXML([("r", "image", "p1.xml")]))] + chain + parts, limits: limits)
        #expect(graph.unreadableRelationshipParts.map(\.error) == [.limitExceeded(.total)])
        #expect(!graph.orphans.isEmpty)
    }

    /// The limit is on the whole package; the part that crosses it gets no relationships, the walk goes on.
    @Test func theNumberOfRelationshipsIsBounded() throws {
        let parts = [
            ("_rels/.rels", relationshipsXML([("r1", "image", "a.xml"), ("r2", "image", "b.xml")])),
            ("a.xml", "<a/>"), ("_rels/a.xml.rels", relationshipsXML([("r", "image", "c.xml")])),
            ("b.xml", "<a/>"), ("_rels/b.xml.rels", relationshipsXML([("r", "image", "d.xml")])),
            ("c.xml", "<a/>"), ("d.xml", "<a/>"),
        ]
        var limits = ReadLimits()
        limits.maxRelationships = 3
        let graph = try built(parts, limits: limits)
        #expect(graph.relationships.count == 3)
        #expect(graph.unreadableRelationshipParts.map(\.part.rawValue) == ["/_rels/b.xml.rels"])
        #expect(graph.unreadableRelationshipParts.map(\.error) == [.limitExceeded(.total)])
        #expect(graph.isReachable(PartName(rawValue: "/c.xml")))

        limits.maxRelationships = 4
        #expect(try built(parts, limits: limits).unreadableRelationshipParts.isEmpty)
    }
}
