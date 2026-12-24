import Foundation
import Testing
import XLPackage

@testable import XLCore
@testable import XLModules

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

private let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
private let office = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
private let relationships = "http://schemas.openxmlformats.org/package/2006/relationships"

private func graph(at url: URL) async throws -> DxfGraph {
    let gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
    let context = try #require(gate.context)
    let package = try #require(gate.package)
    return try await DxfGraph.load(from: package, context: context)
}

private func sheet(_ after: String = "", rows: String = "") -> String {
    "<worksheet xmlns=\"\(main)\" xmlns:x14=\"http://schemas.microsoft.com/office/spreadsheetml/2009/9/main\">"
        + "<sheetData>\(rows)</sheetData>\(after)</worksheet>"
}

private func rule(_ number: String) -> String {
    "<conditionalFormatting sqref=\"A1\"><cfRule type=\"expression\" dxfId=\"\(number)\" priority=\"1\">"
        + "<formula>TRUE</formula></cfRule></conditionalFormatting>"
}

/// Two formats, a bold and an italic one.
private let formats = "<dxfs><dxf><font><b/></font></dxf><dxf><font><i/></font></dxf></dxfs>"

private func book(_ sheetText: String, styles: String = formats, extra: [PackagePart] = []) -> [UInt8] {
    var parts = smallWorkbook(sheet: sheetText).filter { $0.name != "xl/_rels/workbook.xml.rels" }
    parts.append(
        PackagePart(
            "xl/_rels/workbook.xml.rels",
            "<Relationships xmlns=\"\(relationships)\">"
                + "<Relationship Id=\"r1\" Type=\"\(office)/worksheet\" Target=\"worksheets/sheet1.xml\"/>"
                + "<Relationship Id=\"r2\" Type=\"\(office)/styles\" Target=\"styles.xml\"/></Relationships>"))
    parts.append(PackagePart("xl/styles.xml", "<styleSheet xmlns=\"\(main)\">\(styles)</styleSheet>"))
    return zip(parts + extra)
}

private func graph(_ sheetText: String, styles: String = formats, extra: [PackagePart] = []) async throws -> DxfGraph {
    try await withFile(book(sheetText, styles: styles, extra: extra), extension: "xlsx") { try await graph(at: $0) }
}

private func expected(_ card: String) throws -> [String: [String: Any]] {
    let data = try Data(contentsOf: Fixtures.url("\(card)/expected.json"))
    return try #require(JSONSerialization.jsonObject(with: data) as? [String: [String: Any]])
}

@Suite struct DxfGraphFixtureTests {
    @Test func analysisFixtures() async throws {
        for (file, want) in try expected("A-04") {
            guard let expect = (want["expect"] as? [String: Any])?["dxfs"] as? [String: Any] else { continue }
            let found = try await graph(at: Fixtures.url("A-04/\(file)"))
            let counts = [
                "total": found.total, "unused": found.unused.count, "distinct": found.distinct,
                "duplicates": found.duplicates, "outOfRange": found.outOfRange,
            ]
            for (name, value) in expect {
                if let value = value as? Int {
                    #expect(counts[name] == value, "\(file) \(name)")
                } else {
                    let references = try #require(value as? [String: Int], "\(file) \(name)")
                    let mine = Dictionary(uniqueKeysWithValues: found.references.map { ($0.key.rawValue, $0.value) })
                    #expect(mine == references, "\(file)")
                }
            }
        }
    }

    /// The fixtures of the cleanup itself: what blocks it, what is unused, what stays without a reference.
    @Test func cleanupFixtures() async throws {
        let cases = try expected("O-06")
        #expect(cases.count == 15)
        for (file, want) in cases {
            let found = try await graph(at: Fixtures.url("O-06/\(file)"))
            let comment = Comment(rawValue: file)
            #expect(found.refusal.map { [$0.rawValue] } ?? [] == want["blockers"] as? [String], comment)
            if let unused = want["unused"] as? [Int] { #expect(found.unused == unused, comment) }
            if let count = want["references"] as? Int {
                #expect(found.references.values.reduce(0, +) == count, comment)
            }
            if let kept = want["kept"] as? [[Any]] {
                #expect(found.extended == kept.compactMap { $0.last as? Int }, comment)
            }
        }
    }
}

@Suite struct DxfGraphPlaceTests {
    @Test func referencesOfASheet() async throws {
        let text = sheet(
            rule("1") + "<autoFilter ref=\"A1:A2\"><filterColumn colId=\"0\"><colorFilter dxfId=\"1\"/>"
                + "</filterColumn><sortState ref=\"A1:A2\"><sortCondition ref=\"A1\" dxfId=\"0\"/></sortState>"
                + "</autoFilter>")
        let found = try await graph(text)
        #expect(found.refusal == nil)
        #expect(found.references == [.cfRule: 1, .filter: 2])
        #expect(found.unused.isEmpty)
    }

    /// The word in a text is no reference.
    @Test func wordInACell() async throws {
        let rows = "<row r=\"1\"><c r=\"A1\" t=\"inlineStr\"><is><t>dxfId=\"7\" DXFID</t></is></c></row>"
        let found = try await graph(sheet(rule("0"), rows: rows))
        #expect(found.refusal == nil)
        #expect(found.references == [.cfRule: 1])
    }

    @Test(arguments: [
        "<extLst><x14:cfRule dxfId=\"1\"/></extLst>", "<extLst><x14:sortCondition dxfId=\"1\"/></extLst>",
        "<extLst><a fooDXFID=\"1\"/></extLst>", "<extLst><a xmlns:q=\"urn:q\" q:dxfId=\"1\"/></extLst>",
    ])
    func unknownPlaceOnASheet(after: String) async throws {
        let found = try await graph(sheet(rule("0") + after))
        #expect(found.refusal == .unknownReference)
        #expect(found.references == [.cfRule: 1])
    }

    /// The kind of the part counts: the same element elsewhere is another list.
    @Test func elementInAnotherKindOfPart() async throws {
        let view = PackagePart("xl/namedSheetViews/view1.xml", "<a xmlns=\"\(main)\"><colorFilter dxfId=\"0\"/></a>")
        #expect(try await graph(sheet(), extra: [view]).refusal == .unknownReference)
        let styles = PackagePart(
            "xl/richData/richStyles.xml",
            "<styleSheet xmlns=\"\(main)\"><tableStyleElement dxfId=\"0\"/></styleSheet>")
        #expect(try await graph(sheet(), extra: [styles]).refusal == .unknownReference)
    }

    @Test func rulesOutOfPlace() async throws {
        let found = try await graph(sheet("<sheetViews>\(rule("0"))</sheetViews>"))
        #expect(found.refusal == .unexpectedMarkup)
        #expect(found.references == [.cfRule: 1])
    }

    @Test(arguments: ["2", "x", "-1", "4294967296"])
    func pastTheList(number: String) async throws {
        let found = try await graph(sheet(rule(number)))
        #expect(found.refusal == .invalidReference)
        #expect(found.outOfRange == 1)
    }

    @Test func brokenPartWithAReference() async throws {
        let table = PackagePart("xl/tables/table1.xml", "<table dataDxfId=\"0\"")
        #expect(try await graph(sheet(), extra: [table]).refusal == .unreadablePart)
    }

    @Test func tableInUTF16() async throws {
        let text = "<table xmlns=\"\(main)\" dataDxfId=\"0\"/>"
        var bytes: [UInt8] = [0xFF, 0xFE]
        for unit in text.utf16 { bytes += [UInt8(unit & 0xFF), UInt8(unit >> 8)] }
        let found = try await graph(sheet(), extra: [PackagePart("xl/tables/table1.xml", bytes: bytes)])
        #expect(found.refusal == .unsupportedEncoding)
        #expect(found.references == [.table: 1])
    }

    /// With a custom style the parts are read for its name, and not again for the references.
    @Test(arguments: [false, true])
    func partsReadForTheStyles(hasCustomStyle: Bool) async throws {
        let name = hasCustomStyle ? "<cellStyle name=\"Foo\" xfId=\"1\"/>" : ""
        let styles =
            "<cellStyleXfs><xf/><xf/></cellStyleXfs><cellXfs><xf xfId=\"0\"/></cellXfs>"
            + "<cellStyles><cellStyle name=\"Normal\" xfId=\"0\" builtinId=\"0\"/>\(name)</cellStyles>\(formats)"
            + "<tableStyles><tableStyle name=\"dxfId\"><tableStyleElement type=\"x\" dxfId=\"1\"/></tableStyle></tableStyles>"
        func table(_ inside: String) -> [PackagePart] {
            [
                PackagePart("xl/tables/table1.xml", "<table xmlns=\"\(main)\" dataDxfId=\"0\">\(inside)</table>"),
                PackagePart("xl/tables/table2.xml", "<table xmlns=\"\(main)\"/>"),
            ]
        }
        let clean = try await graph(sheet(), styles: styles, extra: table("<a>dxfId</a>"))
        #expect(clean.refusal == nil)
        #expect(clean.references == [.table: 1, .tableStyle: 1])
        #expect(clean.unused.isEmpty)
        // an attribute nobody knows, beside one in its place
        let odd = try await graph(sheet(), styles: styles, extra: table("<a fooDxfId=\"1\"/>"))
        #expect(odd.refusal == .unknownReference)
        #expect(odd.references == [.table: 1, .tableStyle: 1])
        let own = styles.replacingOccurrences(of: "<tableStyle name", with: "<tableStyle oddDxfId=\"1\" name")
        #expect(try await graph(sheet(), styles: own, extra: table("")).refusal == .unknownReference)
    }

    /// `customXml` and document properties are data of their own.
    @Test func otherPeoplesData() async throws {
        let part = PackagePart("customXml/item1.xml", "<a fooDxfId=\"1\"/>")
        #expect(try await graph(sheet(rule("0")), extra: [part]).refusal == nil)
    }
}

@Suite struct DxfWordCounterTests {
    @Test(arguments: [1, 2, 4, 5, 6, 64, 1000])
    func acrossPieces(step: Int) {
        let text = "dxfId=\"1\" DXFID dxfi dxfdxfid fffff" + String(repeating: "f", count: 20)
        let wide = text.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
        for bytes in [Array(text.utf8), wide] {
            var counter = DxfWordCounter()
            var start = 0
            while start < bytes.count {
                let end = min(start + step, bytes.count)
                bytes[start..<end].withUnsafeBytes { counter.feed($0) }
                start = end
            }
            #expect(counter.count == 3)
        }
    }
}
