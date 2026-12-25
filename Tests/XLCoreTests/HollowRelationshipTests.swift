import Crypto
import Foundation
import Testing
import XLPackage

@testable import XLCore

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private let office = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/"
private let cacheType = "application/vnd.openxmlformats-officedocument.spreadsheetml.pivotCacheDefinition+xml"
private let hollow = "<Relationship Type=\"\(office)externalLinkPath\" TargetMode=\"External\"/>"
private let rels = PartName(rawValue: "/xl/pivotCache/_rels/cache.xml.rels")

/// The cache of a pivot table from Google Sheets, or something that only looks like it.
private struct CacheBook {
    var relationships = hollow
    var cache = "<cacheSource type=\"worksheet\"/>"
    var type = cacheType
    var kind = "pivotCacheDefinition"
    var isLinked = true

    var parts: [PackagePart] {
        let list = "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">"
        var parts = smallWorkbook()
        func insert(_ text: String, before end: String, in name: String) {
            guard let index = parts.firstIndex(where: { $0.name == name }) else { return }
            parts[index].data = Array(
                String(decoding: parts[index].data, as: UTF8.self).replacing(end, with: text + end).utf8)
        }
        insert(
            "<Override PartName=\"/xl/pivotCache/cache.xml\" ContentType=\"\(type)\"/>", before: "</Types>",
            in: "[Content_Types].xml")
        if isLinked {
            insert(
                "<Relationship Id=\"r2\" Type=\"\(office)\(kind)\" Target=\"pivotCache/cache.xml\"/>",
                before: "</Relationships>", in: "xl/_rels/workbook.xml.rels")
        }
        parts.append(
            PackagePart(
                "xl/pivotCache/cache.xml",
                "<pivotCacheDefinition xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\" "
                    + "xmlns:r=\"\(office.dropLast())\">\(cache)</pivotCacheDefinition>"))
        parts.append(PackagePart("xl/pivotCache/_rels/cache.xml.rels", "\(list)\(relationships)</Relationships>"))
        return parts
    }

    func gate<Result>(_ body: (PreflightResult) async throws -> Result) async throws -> Result {
        try await withFile(zip(parts), extension: "xlsx") {
            try await body(await preflight($0, limits: ReadLimits(), log: SilentLog()))
        }
    }

    var blockers: [WriteBlocker] {
        get async throws { try await gate { $0.policy.writeBlockers } }
    }
}

@Suite struct HollowRelationshipTests {
    @Test func theFormOfGoogleBlocksNothing() async throws {
        try await CacheBook().gate { gate in
            #expect(gate.policy.writeBlockers.isEmpty && gate.findings.isEmpty)
            let graph = try #require(gate.context?.graph)
            #expect(graph.hollowRelationshipParts == [rels])
            #expect(graph.unreadableRelationshipParts.isEmpty && graph.brokenRelationships.isEmpty)
            // it is no edge
            #expect(graph.relationships.count == 3)
            #expect(graph.relationships(from: PartName(rawValue: "/xl/pivotCache/cache.xml")).isEmpty)
        }
        let fixture = await preflight(
            Fixtures.url("F-01/pos_xlsx_google_pivot.xlsx"), limits: ReadLimits(), log: SilentLog())
        #expect(fixture.policy.writeBlockers.isEmpty && fixture.context?.graph.hollowRelationshipParts.count == 1)
    }

    @Test(arguments: [
        hollow.replacing("Type=", with: "Id=\"r1\" Type="), hollow.replacing("Type=", with: "Target=\"a.xml\" Type="),
        hollow.replacing("Type=", with: "Id=\"\" Type="), hollow.replacing("externalLinkPath", with: "externalLink"),
        hollow.replacing("external", with: "External"), hollow.replacing("=\"External\"", with: "=\"Internal\""),
        hollow.replacing(" TargetMode=\"External\"", with: ""), hollow.replacing("Type=", with: "a=\"1\" Type="),
        hollow.replacing("Type=", with: "xmlns:a=\"urn:a\" a:Id=\"r1\" Type="), hollow + hollow, hollow + "<other/>",
        hollow + "<Relationship Id=\"r1\" Type=\"\(office)pivotCacheRecords\" Target=\"records.xml\"/>",
        hollow.replacing("schemas.openxmlformats.org/officeDocument/2006", with: "purl.oclc.org/ooxml/officeDocument"),
    ])
    func anotherFormIsRefused(list: String) async throws {
        #expect(try await CacheBook(relationships: list).blockers == [.unreadableRelationships], "\(list)")
    }

    @Test func anotherOwnerIsRefused() async throws {
        let refused = [WriteBlocker.unreadableRelationships]
        // the cache names a relationship, by any attribute
        #expect(try await CacheBook(cache: "<cacheSource r:id=\"r1\"/>").blockers == refused)
        #expect(try await CacheBook(cache: "<a><b r:x=\"\"/></a>").blockers == refused)
        #expect(try await CacheBook(cache: "<a>").blockers == refused)
        #expect(try await CacheBook(type: "application/xml").blockers == refused)
        #expect(try await CacheBook(kind: "worksheet").blockers.contains(.unreadableRelationships))
        // nobody reads the list of a part that nothing leads to, as before
        #expect(try await CacheBook(isLinked: false).blockers.isEmpty)
        // the lists of the workbook and of the package are never of this form
        var parts = smallWorkbook()
        parts[3].data = Array(
            ("<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">"
                + "\(hollow)</Relationships>").utf8)
        let gate = try await withFile(zip(parts), extension: "xlsx") {
            await preflight($0, limits: ReadLimits(), log: SilentLog())
        }
        #expect(gate.policy.writeBlockers == refused)
    }

    @Test func aCorrectionOfTheListIsRefused() async throws {
        let edit = ContentEdit(part: rels, site: .node([NodeStep("Relationship", 0)]), operation: .remove)
        let fix = ContentFix(id: FixID(.pivotTypes, 1), place: .part(rels), loss: .none, edits: [edit])
        try await CacheBook().gate { gate in
            #expect(throws: ContentError.execution(.blocked([.unreadableRelationships]))) {
                try ContentPlanner(gate).plan(ContentProposal(fixes: [fix]), mode: .repair)
            }
        }
    }

    /// The copy as it should be, and copies whose list, or the names in the cache, are not those of the source.
    @Test func theChecksOfTheCopyReadTheListThemselves() async throws {
        let whole = "<Relationship Id=\"r1\" Type=\"\(office)externalLinkPath\" Target=\"a\" TargetMode=\"External\"/>"
        let swapped = "<Relationship TargetMode=\"External\" Type=\"\(office)externalLinkPath\"/>"
        for (list, isSame) in [(hollow, true), ("", false), (whole, false), (swapped, false)] {
            let (first, second) = try await check(CacheBook(relationships: list))
            #expect(first.failures.isEmpty == isSame, "\(list)")
            #expect(
                isSame || first.failures.contains(L1Failure(.opcIntegrity, .declarationLost, subjects: [.part(rels)])))
            #expect(second.isEmpty == isSame, "\(list)")
        }
        let (named, _) = try await check(CacheBook(cache: "<cacheSource r:id=\"r1\"/>"))
        #expect(named.failures.contains(L1Failure(.packageReadable, .newWriteBlocker, subjects: [.part(rels)])))
    }

    private func check(_ copy: CacheBook) async throws -> (L1Report, [BookPartDifference]) {
        let bytes = zip(CacheBook().parts)
        return try await withFile(bytes, extension: "xlsx") { source in
            let gate = await preflight(source, limits: ReadLimits(), log: SilentLog())
            return try await withFile(zip(copy.parts), extension: "xlsx") { url in
                let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
                let plan = ExecutionPlan(selected: [], changes: [], scope: .none, requiredConfirmations: [])
                let first = try L1Validator.validate(
                    result: try ReadOnlyFile(url: url), source: gate, sourceSHA256: hash, plan: plan)
                let other = await preflight(url, limits: ReadLimits(), log: SilentLog())
                let second = try #require(try await BookComparison.compare(source: gate, copy: other))
                return (first, second.partDifferences)
            }
        }
    }
}
