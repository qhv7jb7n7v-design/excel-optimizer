import Crypto
import Foundation
import Testing

@testable import XLCore

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private let main = "http://schemas.openxmlformats.org/"
private let office = main + "officeDocument/2006/relationships/"
private let sheetML = "application/vnd.openxmlformats-officedocument.spreadsheetml."
private let types = "[Content_Types].xml"
private let links = "xl/_rels/workbook.xml.rels"
private let second = PartName(rawValue: "/xl/worksheets/sheet2.xml")

private func link(_ id: String, _ type: String, _ target: String) -> String {
    "<Relationship Id=\"\(id)\" Type=\"\(type.hasPrefix("http") ? "" : office)\(type)\" Target=\"\(target)\"/>"
}

private func declared(_ part: String, _ type: String) -> String {
    "<Override PartName=\"\(part)\" ContentType=\"\(type)\"/>"
}

/// Two sheets, the second without a relationship, and room for what is broken.
private struct Book {
    var links = ""
    var root = ""
    var types = ""
    var extra: [PackagePart] = []
    var secondName = "xl/worksheets/sheet2.xml"
    var secondType = "worksheet+xml"
    var formula = "<v>1</v>"

    func parts() -> [PackagePart] {
        func list(_ links: String) -> String {
            "<Relationships xmlns=\"\(main)package/2006/relationships\">\(links)</Relationships>"
        }
        let sheet = { (body: String) in
            "<worksheet xmlns=\"\(main)spreadsheetml/2006/main\"><sheetData><row r=\"1\"><c r=\"A1\">\(body)</c></row>"
                + "</sheetData></worksheet>"
        }
        return [
            PackagePart(
                "[Content_Types].xml",
                "<Types xmlns=\"\(main)package/2006/content-types\"><Default Extension=\"xml\" "
                    + "ContentType=\"application/xml\"/><Default Extension=\"rels\" "
                    + "ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/>"
                    + declared("/xl/workbook.xml", sheetML + "sheet.main+xml")
                    + declared("/xl/worksheets/sheet1.xml", sheetML + "worksheet+xml")
                    + declared("/" + secondName, sheetML + secondType) + types + "</Types>"),
            PackagePart("_rels/.rels", list(link("r1", "officeDocument", "xl/workbook.xml") + root)),
            PackagePart(
                "xl/workbook.xml",
                "<workbook xmlns=\"\(main)spreadsheetml/2006/main\" xmlns:r=\"\(office.dropLast())\"><sheets>"
                    + "<sheet name=\"A\" sheetId=\"1\" r:id=\"r1\"/><sheet name=\"B\" sheetId=\"2\" r:id=\"r2\"/>"
                    + "</sheets></workbook>"),
            PackagePart(
                "xl/_rels/workbook.xml.rels",
                list(link("r1", "worksheet", "worksheets/sheet1.xml") + links)),
            PackagePart("xl/worksheets/sheet1.xml", sheet(formula)), PackagePart(secondName, sheet("<v>7</v>")),
        ] + extra
    }

    func with(_ change: (inout Book) -> Void) -> Book {
        var copy = self
        change(&copy)
        return copy
    }

    func open<Result>(_ body: (PreflightResult, ZipPackage) async throws -> Result) async throws -> Result {
        try await withFile(zip(parts()), extension: "xlsx") { url in
            let source = await preflight(url, limits: ReadLimits(), log: SilentLog())
            return try await body(source, try #require(source.package as? ZipPackage))
        }
    }

    /// The texts of the copy that `make` leads to, when L1 lets it pass.
    func corrected(_ make: (ContentPackageEdits, PackageGraph) throws -> [ContentEdit]?) async throws -> [String:
        String]
    {
        let sourceBytes = zip(parts())
        return try await open { source, package in
            let context = try #require(source.context)
            let edits = try #require(try make(ContentPackageEdits(package, context: context), context.graph))
            let fix = ContentFix(id: FixID(.customPartLost, 1), place: .workbook, loss: .none, edits: edits)
            let plan = try ContentPlanner(source).plan(ContentProposal(fixes: [fix]), mode: .repair)
            let cuts = try ContentCutter.locate(plan, in: package, limits: ReadLimits())
            let writer = ZipWriter(source: package.file, index: package.index)
            let transformer = try PartTransformer(
                content: cuts, package: package, xmlLimits: ReadLimits(), writer: writer)
            let sink = MemorySink()
            _ = try await writer.write(
                to: sink, actions: transformer.actions, replacement: { try await transformer.replacement($0) })
            return try await withFile(sink.bytes, extension: "tmp") { url in
                let digest = SHA256.hash(data: Data(sourceBytes)).map { String(format: "%02x", $0) }.joined()
                let report = try L1Validator.validate(
                    result: try ReadOnlyFile(url: url), source: source, sourceSHA256: digest,
                    content: ContentL1Plan(
                        edited: Set(plan.parts.map(\.part)), calculationChain: plan.removedParts.first))
                #expect(report.failures.isEmpty)
                let copy = await preflight(url, limits: ReadLimits(), log: SilentLog())
                let result = try #require(copy.package)
                var texts: [String: String] = [:]
                for part in plan.parts.map(\.part) {
                    let bytes = try result.stream(part).readAll(maxBytes: 1 << 20)
                    texts[String(part.rawValue.dropFirst())] = String(decoding: bytes, as: UTF8.self)
                }
                return texts
            }
        }
    }
}

private final class MemorySink: ByteSink {
    private(set) var bytes: [UInt8] = []
    var bytesWritten: Int64 { Int64(bytes.count) }
    func write(_ new: UnsafeRawBufferPointer) throws { bytes += new }
}

@Suite struct ContentPackageEditsTests {
    private static let sheetLink = link("r2", "worksheet", "worksheets/sheet2.xml")

    private func text(_ name: String, of book: Book) -> String? {
        book.parts().first { $0.name == name }.map { String(decoding: $0.data, as: UTF8.self) }
    }

    // MARK: inserted, led elsewhere

    @Test func aSheetGetsARelationshipOfItsOwn() async throws {
        let book = Book()
        let copy = try await book.corrected { edits, _ in try edits.binding(second, to: "r2").map { [$0] } }
        #expect(copy == [links: text(links, of: book.with { $0.links = Self.sheetLink })])
    }

    @Test func aBrokenRelationshipLeadsToTheSheet() async throws {
        let book = Book(links: link("r2", "worksheet", "worksheets/gone.xml") + link("r3", "hyperlink", "#a"))
        let copy = try await book.corrected { edits, _ in try edits.binding(second, to: "r2").map { [$0] } }
        #expect(
            copy == [links: text(links, of: book.with { $0.links = Self.sheetLink + link("r3", "hyperlink", "#a") })])
    }

    @Test func aSheetOfAnotherFolderIsNamedFromTheRoot() async throws {
        let book = Book(secondName: "other/sheet2.xml")
        let copy = try await book.corrected { edits, _ in
            try edits.binding(PartName(rawValue: "/other/sheet2.xml"), to: "r2").map { [$0] }
        }
        #expect(copy[links]?.contains(link("r2", "worksheet", "/other/sheet2.xml")) == true)
    }

    @Test func aSheetIsNotBoundByGuess() async throws {
        let broken = link("r2", "worksheet", "worksheets/gone.xml")
        let books: [(Book, PartName, String)] = [
            (Book(), PartName(rawValue: "/xl/worksheets/sheet1.xml"), "r2"),  // it has an owner
            (Book(), PartName(rawValue: "/xl/worksheets/sheet3.xml"), "r2"),  // it is not there
            (Book(), second, "r1"), (Book(), second, ""), (Book(secondType: "table+xml"), second, "r2"),
            (Book(links: broken + broken), second, "r2"),
            (Book(links: link("r2", "theme", "theme/theme1.xml")), second, "r2"),
            (Book(secondName: "xl/worksheets/sheet 2.xml"), PartName(rawValue: "/xl/worksheets/sheet 2.xml"), "r2"),
            (Book(secondName: "xl/worksheets/sheet%202.xml"), PartName(rawValue: "/xl/worksheets/sheet%202.xml"), "r2"),
        ]
        for (index, (book, part, id)) in books.enumerated() {
            let edit = try await book.open { source, package in
                try ContentPackageEdits(package, context: try #require(source.context)).binding(part, to: id)
            }
            #expect(edit == nil, "\(index)")
        }
    }

    // MARK: taken away

    @Test func lostTargetsGoWithTheirDeclarations() async throws {
        let core = main + "package/2006/relationships/metadata/core-properties"
        let kept = link("r4", "hyperlink", "#a")
        let theme = declared("/xl/theme/theme1.xml", "application/vnd.openxmlformats-officedocument.theme+xml")
        let props = declared("/docProps/core.xml", "application/vnd.openxmlformats-package.core-properties+xml")
        let sound = Book(links: Self.sheetLink + kept)
        let book = sound.with {
            $0.links = Self.sheetLink + link("r3", "theme", "theme/theme1.xml") + kept
            $0.root = link("r2", core, "docProps/core.xml") + link("r3", "extended-properties", "docProps/app.xml")
            $0.types = theme + props
        }
        let copy = try await book.corrected { edits, graph in
            try edits.removal(of: graph.brokenRelationships).flatMap { try #require($0) }
        }
        #expect(copy.count == 3)
        for (name, text) in copy { #expect(text == self.text(name, of: sound), "\(name)") }
    }

    @Test func aDeclarationOfTwoRelationshipsGoesOnce() async throws {
        let book = Book(
            links: Self.sheetLink + link("r3", "theme", "theme/theme1.xml") + link("r4", "theme", "Theme/theme1.xml"),
            types: declared("/xl/theme/theme1.xml", "application/xml"))
        let counts = try await book.open { source, package in
            let context = try #require(source.context)
            return try ContentPackageEdits(package, context: context)
                .removal(of: context.graph.brokenRelationships).map { $0?.count }
        }
        #expect(counts == [2, 1])
    }

    @Test func whatIsThereIsNotTakenAway() async throws {
        let item = PackagePart("customXml/item 1.xml", "<a/>")
        let gone = link("r3", "customXml", "../customXml/item2.xml")
        let books = [
            Book(links: link("r3", "customXml", "../customXml/item%201.xml"), extra: [item]),
            Book(links: link("r3", "customXml", #"..\CustomXML\item 1.xml"#), extra: [item]),
            Book(links: gone + gone),  // which of the two is not known
        ]
        for (index, book) in books.enumerated() {
            let edits = try await book.open { source, package in
                let context = try #require(source.context)
                let broken = context.graph.brokenRelationships
                #expect(!broken.isEmpty, "\(index)")
                return try ContentPackageEdits(package, context: context)
                    .removal(of: broken + context.graph.relationships(from: nil))
            }
            #expect(edits.allSatisfy { $0 == nil }, "\(index)")
        }
    }

    // MARK: the calculation chain

    private static let chained = Book(
        links: sheetLink + link("r9", "calcChain", "calcChain.xml"),
        types: declared("/xl/calcChain.xml", sheetML + "calcChain+xml"),
        extra: [
            PackagePart(
                "xl/calcChain.xml",
                "<calcChain xmlns=\"\(main)spreadsheetml/2006/main\"><c r=\"A1\" i=\"1\"/></calcChain>")
        ],
        formula: "<f>1+1</f><v>2</v>")

    private static func losing() throws -> [ContentEdit] {
        let address = try #require(CellAddress(row: 1, column: 1))
        return [
            ContentEdit(
                part: PartName(rawValue: "/xl/worksheets/sheet1.xml"), site: .cell(address, .formula),
                operation: .remove)
        ]
    }

    @Test func aChainGoesOnlyWhenTheCopyWouldPass() async throws {
        let losing = try Self.losing()
        #expect(try await Self.chained.corrected { _, _ in losing }.count == 3)

        func list(_ links: String) -> String {
            "<Relationships xmlns=\"\(main)package/2006/relationships\">\(links)</Relationships>"
        }
        let orphan = "xl/drawings/_rels/drawing7.xml.rels"
        let refused = [
            // another kind of relationship leads to it, from a part in use and from one that nothing uses
            Self.chained.with { $0.links += link("r8", "customXml", "calcChain.xml") },
            Self.chained.with { $0.extra.append(PackagePart(orphan, list(link("r1", "image", "../calcChain.xml")))) },
            Self.chained.with {
                $0.extra.append(PackagePart(orphan, list(link("r1", "image", "/xl/calc%43hain.xml"))))
            },
            // nobody knows what this one says
            Self.chained.with { $0.extra.append(PackagePart(orphan, "<Relationships")) },
            // two chains
            Self.chained.with {
                $0.links += link("r8", "calcChain", "calcChain2.xml")
                $0.types += declared("/xl/calcChain2.xml", sheetML + "calcChain+xml")
                $0.extra.append(
                    PackagePart("xl/calcChain2.xml", "<calcChain xmlns=\"\(main)spreadsheetml/2006/main\"/>"))
            },
            // the relationship finds nothing, and yet the chain is there
            Self.chained.with {
                $0.links = Self.sheetLink + link("r9", "calcChain", "calc%43hain.xml")
                $0.types = ""
            },
        ]
        for (index, book) in refused.enumerated() {
            // before anything is written
            await #expect("\(index)") {
                try await book.corrected { _, _ in losing }
            } throws: { error in
                if case .execution(.sourcePartUnreadable)? = error as? ContentError { true } else { false }
            }
        }
    }
}
