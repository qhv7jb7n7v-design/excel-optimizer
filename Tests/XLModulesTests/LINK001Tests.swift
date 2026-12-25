import Foundation
import Testing

@testable import XLCore
@testable import XLModules

@Suite struct LINK001Tests {
    @Test(.enabled(if: NamesReference.isAvailable, "python3 is not available"))
    func everyFixtureIsWrittenAsTheReferenceDoes() async throws {
        let copies = try await writeEverySelection(of: "LINK-001")
        #expect(copies == 35, "\(copies)")
        print("T12: \(copies) copies")
    }

    @Test func theOperation() async throws {
        let source = try await NamesBook(links: 3, formula: "[2]D!A1").open()
        let found = try #require(source.links.opportunities.first)
        #expect(source.offered == [NamesSource.links] && found.id == NamesSource.links)
        #expect(found.risk == .medium && found.benefit == .size && !found.selectedByDefault)
        #expect(found.confirmations == [.externalLinkRemoval])
        let entries = try #require(source.gate.context?.index)
        let parts = [1, 3].map { PartName(rawValue: "/xl/externalLinks/externalLink\($0).xml") }
        #expect(found.heuristic?.bytes == parts.reduce(0) { $0 + (entries.entry(for: $1)?.footprint ?? 0) })
        let plan = try source.planner().plan(selection: source.offered)
        #expect(plan.book?.removedLinks == [1, 3])
        #expect(try await NamesBook(links: 3, formula: "1").open(declined: [.externalLinkRemoval]).offered.isEmpty)
    }

    /// The links wait for the names: the operation is offered, and alone it removes nothing.
    @Test func linksHeldByUnusedNames() async throws {
        let source = try await NamesBook(names: NamesBook.name("Far", "[1]D!A1"), links: 1, formula: "1").open()
        #expect(source.offered.map(\.rawValue).sorted() == ["LINK-001", "NAME-001.external"])
        let alone = try #require(try source.planner().plan(selection: [NamesSource.links]).book)
        #expect(alone.removedLinks.isEmpty && alone.waitingLinks == [1])
        #expect(try source.planner().plan(selection: source.offered).book?.removedLinks == [1])
    }

    @Test func nothingToOffer() async throws {
        let used = try await NamesBook(links: 1, formula: "[1]D!A1").open()
        #expect(used.offered.isEmpty && used.codes == ["LINK-001.nothingUnused"])
        let object = try await NamesSource(Fixtures.url("LINK-001/neg_ole_link_moves.xlsx"))
        #expect(!object.offered.contains(NamesSource.links))
        #expect(object.links.findings.map(\.code.rawValue) == ["LINK-001.linkNumberInUnknownPlace"])
        #expect(try await NamesBook(formula: "1").open().links.findings.isEmpty)
    }

    /// Link 3 can go only without `Low`: with it link 1 goes too, and the number of link 2 cannot change.
    @Test func moreNamesMayHelpLess() async throws {
        let names = NamesBook.name("Low", "[1]D!A1") + NamesBook.name("Odd", "1", " comment=\"[2]\"")
        let source = try await NamesBook(names: names, links: 3, formula: "Odd+[2]D!A1").open()
        #expect(source.offered.contains(NamesSource.links))
        let planner = try source.planner()
        #expect(try planner.plan(selection: [NamesSource.links]).book?.removedLinks == [3])
        #expect(try planner.plan(selection: source.offered).book?.linkRefusal == .linkNumberInUnknownPlace)
    }

    // MARK: К-4

    /// L1 deletes only what the content type calls an external link.
    @Test func aLinkOfAnotherType() async throws {
        let source = try await NamesBook(links: 2, formula: "[1]D!A1", linkType: "application/x+xml").open()
        #expect(source.offered.isEmpty && source.codes == ["LINK-001.notExternalLink"])
    }

    /// The link would leave an orphan behind, and L1 would refuse the whole copy: the link stays, and we say why.
    @Test func aLinkWithAPartOfItsOwn() async throws {
        let source = try await NamesSource(Fixtures.url("LINK-001/pos_link_with_part.xlsx"))
        #expect(source.offered == [NamesSource.links] && source.codes == ["LINK-001.linkHasParts"])
        #expect(try source.planner().plan(selection: source.offered).book?.removedLinks == [3, 4])
        #expect(
            source.links.findings.first?.message.arguments == [
                .part(PartName(rawValue: "/xl/externalLinks/externalLink2.xml")), .integer(1),
            ])
    }

    @Test func aRelationshipUsedOutsideTheList() async throws {
        let use = "<extLst><ext uri=\"u\"><x xmlns=\"urn:x\" r:id=\"l2\"/></ext></extLst>"
        let source = try await NamesBook(links: 2, formula: "[1]D!A1", inWorkbook: use).open()
        #expect(source.offered.isEmpty && source.codes == ["LINK-001.relationshipUsed"])
        let other = try await NamesBook(
            links: 2, formula: "[1]D!A1", inWorkbook: use.replacing("l2", with: "l1")
        ).open()
        #expect(other.offered == [NamesSource.links])
    }

    @Test func onlyAnExternalLinkPasses() async throws {
        let source = try await NamesBook(links: 1, formula: "1").open()
        let package = try #require(source.gate.package)
        let context = try #require(source.gate.context)
        let workbook = PartName(rawValue: "/xl/workbook.xml")
        func passes(_ part: String, of owner: PartName) throws -> Bool {
            try DeletedPartCheck.isExternalLink(PartName(rawValue: part), of: owner, package, context)
        }
        #expect(try passes("/xl/externalLinks/externalLink1.xml", of: workbook))
        #expect(try !passes("/xl/externalLinks/externalLink1.xml", of: PartName(rawValue: "/xl/other.xml")))
        #expect(try !passes("/xl/worksheets/sheet1.xml", of: workbook))
        #expect(try !passes("/xl/workbook.xml", of: workbook))
    }
}
