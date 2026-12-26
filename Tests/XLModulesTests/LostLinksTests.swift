import Foundation
import Testing

@testable import XLCore
@testable import XLModules

// A workbook that lost a relationship and kept the part: what the part mentions stays, and so does whatever the lost
// relationship may have led to. The modules and the checks of the copy are asked separately.

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private typealias Book = [String: String]

/// The parts of a fixture as Latin-1, so that a picture survives.
private func parts(of fixture: String) async throws -> Book {
    let gate = await preflight(Fixtures.url(fixture), limits: ReadLimits(), log: SilentLog())
    let package = try #require(gate.package)
    var found: Book = [:]
    for part in try #require(gate.context).index.parts {
        let bytes = try package.stream(part).readAll(maxBytes: 1 << 24)
        found[String(part.rawValue.dropFirst())] = String(String.UnicodeScalarView(bytes.map { Unicode.Scalar($0) }))
    }
    return found
}

private func open<Value>(_ book: Book, _ body: (PreflightResult) async throws -> Value) async throws -> Value {
    let entries = book.sorted { $0.key < $1.key }.map { name, text in
        PackagePart(name, bytes: text.unicodeScalars.map { UInt8(truncatingIfNeeded: $0.value) })
    }
    return try await withFile(zip(entries), extension: "xlsx") { url in
        try await body(await preflight(url, limits: ReadLimits(), log: SilentLog()))
    }
}

extension Book {
    /// Cuts the one element `name` that has `text` in its tag.
    fileprivate mutating func cut(_ name: String, with text: String, from part: String) throws {
        let source = try #require(self[part])
        let tags = source.matches(of: try Regex("<\(name) [^>]*>")).filter { source[$0.range].contains(text) }
        #expect(tags.count == 1)
        self[part] = source.replacingCharacters(in: try #require(tags.first).range, with: "")
    }

    fileprivate mutating func put(_ new: String, for old: String, in part: String) throws {
        let source = try #require(self[part])
        #expect(source.contains(old))
        self[part] = source.replacing(old, with: new)
    }
}

private let bookLinks = "xl/_rels/workbook.xml.rels"

private struct Offer {
    let names: Set<String>
    let codes: Set<String>
}

private func offer(_ optimizer: any Optimizer, _ book: Book) async throws -> Offer {
    try await open(book) { gate in
        let output = try await optimizer.propose(try #require(gate.package), context: try #require(gate.context))
        let names = output.opportunities.compactMap(\.changeSet.book).flatMap(\.basis.candidates).map(\.index)
        return Offer(
            names: Set(output.opportunities.map(\.id.rawValue) + names.map { "\($0)" }),
            codes: Set(output.findings.map(\.code.rawValue)))
    }
}

@Suite struct LostLinksTests {
    // MARK: names

    @Test("A query nothing leads to still uses its name", arguments: ["", "/unknown"])
    func queriesAreFound(type: String) async throws {
        let queries = "xl/queries/item1.xml"
        var book = try await parts(of: "NAME-001/neg_power_query_elsewhere.xlsx")
        let whole = try await offer(NameOptimizer(), book)
        if type.isEmpty {
            try book.cut("Relationship", with: "queries/item1.xml", from: bookLinks)
        } else {
            try book.put("relationships\(type)\"", for: "relationships/customXml\"", in: bookLinks)
        }
        #expect(try await offer(NameOptimizer(), book).names == whole.names)

        // the check of two workbooks finds it by itself
        var copy = book
        let text = try #require(copy["xl/workbook.xml"])
        copy["xl/workbook.xml"] = text.replacing(
            "<definedName name=\"InQuery\">Sheet1!$A$1</definedName>", with: "")
        #expect(copy["xl/workbook.xml"] != text && copy[queries] != nil)
        let result = try await open(book) { source in
            try await open(copy) { copy in try await BookComparison.compare(source: source, copy: copy) }
        }
        #expect(try #require(result).nameDifferences.map(\.kind) == [.used])
    }

    @Test func dataNothingLeadsToIsReadAsADocument() async throws {
        var book = try await parts(of: "NAME-001/neg_new_part_data.xlsx")
        let whole = try await offer(NameOptimizer(), book)
        try book.cut("Relationship", with: "customXml/view.xml", from: bookLinks)
        #expect(try await offer(NameOptimizer(), book).names == whole.names)
    }

    @Test func theJournalOfASharedWorkbookIsFound() async throws {
        var book = try await parts(of: "NAME-001/neg_shared_history.xlsx")
        try book.cut("Relationship", with: "revisionHeaders.xml", from: bookLinks)
        let found = try await offer(NameOptimizer(), book)
        #expect(found.names.isEmpty && found.codes == ["NAME-001.sharedWorkbookHistory"])

        let copy = book.mapValues { text in
            text.replacing(#/<definedName [^>]*>[^<]*<\/definedName>/#, with: "")
                .replacing("<definedNames></definedNames>", with: "")
        }
        let result = try await open(book) { source in
            try await open(copy) { copy in try await BookComparison.compare(source: source, copy: copy) }
        }
        #expect(try #require(result).unreadable.map(\.part.rawValue) == ["/xl/revisions/revisionHeaders.xml"])
    }

    // MARK: links

    @Test func aLinkOutOfTheListKeepsTheOthers() async throws {
        var book = try await parts(of: "LINK-001/pos_unused_last.xlsx")
        #expect(try await offer(LinkOptimizer(), book).names.contains("LINK-001"))
        try book.cut("Relationship", with: "rIdL1", from: bookLinks)
        try book.cut("externalReference", with: "rIdL1", from: "xl/workbook.xml")
        let found = try await offer(LinkOptimizer(), book)
        #expect(found.names.isEmpty && found.codes == ["LINK-001.linkListBroken"])
        #expect(try await isLinkRemovable("/xl/externalLinks/externalLink2.xml", book) == false)
    }

    private func isLinkRemovable(_ part: String, _ book: Book) async throws -> Bool {
        try await open(book) { gate in
            let package = try #require(gate.package as? ZipPackage)
            return RemovablePart.isExternalLink(
                PartName(rawValue: part), in: try #require(gate.context).graph, package: package,
                witness: PartWitness(package, limits: ReadLimits()), limits: ReadLimits())
        }
    }

    // MARK: parts

    private func kind(_ part: String, _ book: Book) async throws -> BookExpectedAbsence.Kind? {
        try await open(book) { gate in
            let package = try #require(gate.package as? ZipPackage)
            return RemovablePart.kind(
                of: PartName(rawValue: part), in: try #require(gate.context).graph, package: package,
                witness: PartWitness(package, limits: ReadLimits()), limits: ReadLimits())
        }
    }

    @Test("The thumbnail may be the picture of a drawing", arguments: ["gone", "external", "other id", "vml"])
    func thumbnailStays(_ damage: String) async throws {
        let links = "xl/drawings/_rels/drawing1.xml.rels"
        var book = try await parts(of: "META-001/neg_thumbnail_shared.xlsx")
        switch damage {
        case "gone", "vml": try book.cut("Relationship", with: "thumbnail.jpeg", from: links)
        case "external":
            try book.put("TargetMode=\"External\" Target=\"", for: "Target=\"", in: links)
        default:
            // the drawing names what it has, and somebody else what it has not
            try book.cut("Relationship", with: "thumbnail.jpeg", from: links)
            try book.put("r:embed=\"\"", for: "r:embed=\"rId1\"", in: "xl/drawings/drawing1.xml")
            try book.put(
                "<picture xmlns:q=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\" "
                    + "q:id=\"rId7\"/></worksheet>",
                for: "</worksheet>", in: "xl/worksheets/sheet1.xml")
        }
        if damage == "vml" {
            try book.put("r:embed=\"\"", for: "r:embed=\"rId1\"", in: "xl/drawings/drawing1.xml")
            book["xl/drawings/vmlDrawing1.vml"] =
                "<xml xmlns:v=\"urn:schemas-microsoft-com:vml\" xmlns:o=\"urn:schemas-microsoft-com:office:office\">"
                + "<v:shape><v:imagedata o:relid=\"rId1\"/></v:shape></xml>"
            try book.put(
                "<Default Extension=\"vml\" ContentType=\"application/vnd.openxmlformats-officedocument.vmlDrawing\"/>"
                    + "</Types>", for: "</Types>", in: "[Content_Types].xml")
        }
        let found = try await offer(MetadataOptimizer(), book)
        #expect(!found.names.contains("META-001.thumbnail") && found.codes.contains("META-001.lostReference"))
        #expect(try await kind("/docProps/thumbnail.jpeg", book) == nil)
    }

    @Test func thumbnailGoesWhenNobodyMayWantIt() async throws {
        var book = try await parts(of: "META-001/neg_thumbnail_shared.xlsx")
        try book.cut("Relationship", with: "thumbnail.jpeg", from: "xl/drawings/_rels/drawing1.xml.rels")
        try book.put("r:embed=\"\"", for: "r:embed=\"rId1\"", in: "xl/drawings/drawing1.xml")
        #expect(try await offer(MetadataOptimizer(), book).names == ["META-001.thumbnail"])
        #expect(try await kind("/docProps/thumbnail.jpeg", book) == .thumbnail)
    }

    @Test func printerSettingsOfALostRelationshipStay() async throws {
        let part = "/xl/printerSettings/printerSettings1.bin"
        var book = try await parts(of: "META-001/pos_printer_settings.xlsx")
        #expect(try await offer(MetadataOptimizer(), book).names.contains("META-001.printerSettings"))
        #expect(try await kind(part, book) == .printerSettings)
        let links = try #require(
            book.keys.first { $0.contains("_rels/sheet") && book[$0]?.contains("Settings1") == true })
        let id = try #require(book[links]?.firstMatch(of: #/Id="([^"]+)"/#)?.output.1)
        try book.put("Id=\"other\"", for: "Id=\"\(id)\"", in: links)
        #expect(try await !offer(MetadataOptimizer(), book).names.contains("META-001.printerSettings"))
        #expect(try await kind(part, book) == nil)
    }

    // MARK: cells

    @Test(
        "A table or notes without their sheet protect every sheet", arguments: ["tables/table1.xml", "comments1.xml"])
    func lostTableProtectsTheSheets(_ target: String) async throws {
        var book = try await parts(of: "RANGE-001/pos_protected_regions.xlsx")
        #expect(try await offer(RangeTrimOptimizer(), book).names.contains("RANGE-001"))
        try book.cut("Relationship", with: target, from: "xl/worksheets/_rels/sheet1.xml.rels")
        #expect(try await offer(RangeTrimOptimizer(), book).names.isEmpty)
    }

    @Test func sheetOutOfTheListKeepsTheFormats() async throws {
        var book = try await parts(of: "RANGE-001/pos_protected_regions.xlsx")
        book["xl/worksheets/sheet7.xml"] = try #require(book["xl/worksheets/sheet1.xml"])
        try book.put(
            "<Override PartName=\"/xl/worksheets/sheet7.xml\" ContentType=\"application/"
                + "vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml\"/></Types>",
            for: "</Types>", in: "[Content_Types].xml")
        #expect(try await offer(RangeTrimOptimizer(), book).names.isEmpty)
    }
}
