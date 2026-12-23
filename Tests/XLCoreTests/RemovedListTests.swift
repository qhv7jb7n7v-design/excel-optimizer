import Foundation
import Testing

@testable import XLCore
@testable import XLPackage

// The rows of removed names and links (techcard NAME-001, 11.1).

private let main = "http://schemas.openxmlformats.org/"

@Suite struct RemovedListTests {
    /// Addresses come out as `<…>`.
    private func shown(_ body: String) -> String {
        RemovedBody(body).pieces.map { piece in
            switch piece {
            case .text(let text): text
            case .address(let address): "<\(address.value)>"
            }
        }.joined()
    }

    @Test(arguments: [
        ("[3]Data!$A$1", "[3]Data!$A$1"), ("'[3]It''s'!$A$1+[12]!Name", "'[3]It''s'!$A$1+[12]!Name"),
        ("#REF!+'My Sheet'!$A$1:$B$2", "#REF!+'My Sheet'!$A$1:$B$2"), ("1.5E+3/2", "1.5E+3/2"),
        ("Table1[[#All],[Col A]:[Col B]]", "Table1[[#All],[Col A]:[Col B]]"), ("\"dd/mm\"", "\"dd/mm\""),
        ("\"a\"\"b\"&{1,2;3,4}", "\"a\"\"b\"&{1,2;3,4}"), ("", ""), ("'S1:S 2'!A1", "'S1:S 2'!A1"),
        // addresses
        ("'C:\\Dir\\[Book.xlsx]S 1'!$A$1", "'<C:\\Dir\\[Book.xlsx]>S 1'!$A$1"),
        ("'C:\\Dir\\[3]S'!$A$1", "'<C:\\Dir\\[3]>S'!$A$1"), ("'[Book]S'!A1", "'<[Book]>S'!A1"),
        ("[Book.xlsx]S!$A$1+1", "[<Book.xlsx>]S!$A$1+1"), ("1+[Book]S!A1", "1+[<Book>]S!A1"),
        ("'https://host/a b/Book.xlsx'!Name", "'<https://host/a b/Book.xlsx>'!Name"),
        ("'Book 1.xlsx'!Name", "'<Book 1.xlsx>'!Name"), ("Book.xlsx!Name", "<Book.xlsx>!Name"),
        ("INDIRECT(\"[Book]S!A1\")", "INDIRECT(\"<[Book]S!A1>\")"),
        ("HYPERLINK(\"https://host/x\",\"go\")", "HYPERLINK(\"<https://host/x>\",\"go\")"),
        ("\"\\\\server\\share\"&\"x\"", "\"<\\\\server\\share>\"&\"x\""),
        ("\"../dir/book.xlsx\"", "\"<../dir/book.xlsx>\""), ("\"mailto:a@b.c\"", "\"<mailto:a@b.c>\""),
        ("Excel|'C:\\x.xls'!R1C1", "<Excel|>'<C:\\x.xls>'!R1C1"), ("srv|'plain'!item", "<srv|>'<plain>'!item"),
        // nothing closes them
        ("'C:\\Dir\\[Book.xlsx]S", "'<C:\\Dir\\[Book.xlsx]>S"), ("\"C:\\x", "\"<C:\\x>"),
        ("[Book.xlsx", "[<Book.xlsx>"),
        ("'", "'"), ("[", "["),
    ])
    func anAddressInABodyIsAPieceOfItsOwn(_ body: String, _ expected: String) {
        #expect(shown(body) == expected)
    }

    private func book() async throws -> (gate: PreflightResult, folder: URL) {
        let relationships = "\(main)officeDocument/2006/relationships"
        var parts = smallWorkbook(
            workbook: #"<workbook xmlns="\#(main)spreadsheetml/2006/main" xmlns:r="\#(relationships)"><sheets>"#
                + #"<sheet name="S" sheetId="1" r:id="r1"/></sheets><externalReferences><externalReference r:id="L1"/>"#
                + #"<externalReference r:id="L2"/></externalReferences><definedNames>"#
                + #"<definedName name="Used">S!$A$1</definedName><definedName name="Lost" localSheetId="0">#REF!</definedName>"#
                + #"<definedName name="Far" hidden="1">[2]D!$A$1</definedName><definedName name="Plain">1&amp;2</definedName>"#
                + #"<definedName name="Quiet" hidden="1">1</definedName><definedName name="Macro" xlm="?">1</definedName>"#
                + "</definedNames></workbook>",
            sheet: #"<worksheet xmlns="\#(main)spreadsheetml/2006/main"><sheetData/></worksheet>"#)
        func rels(_ items: String) -> String {
            #"<Relationships xmlns="\#(main)package/2006/relationships">\#(items)</Relationships>"#
        }
        func link(_ number: Int) -> String {
            #"<Relationship Id="L\#(number)" Type="\#(relationships)/externalLink" Target="externalLinks/externalLink\#(number).xml"/>"#
        }
        parts[3] = PackagePart(
            "xl/_rels/workbook.xml.rels",
            rels(
                #"<Relationship Id="r1" Type="\#(relationships)/worksheet" Target="worksheets/sheet1.xml"/>"# + link(1)
                    + link(2)))
        for number in 1...2 {
            parts.append(
                PackagePart(
                    "xl/externalLinks/externalLink\(number).xml",
                    #"<externalLink xmlns="\#(main)spreadsheetml/2006/main"/>"#))
        }
        parts.append(
            PackagePart(
                "xl/externalLinks/_rels/externalLink2.xml.rels",
                rels(
                    #"<Relationship Id="x" Type="\#(relationships)/externalLinkPath" Target="file:///C:/Far.xlsx" TargetMode="External"/>"#
                )))
        let folder = FileManager.default.temporaryDirectory.appending(path: "xlopt-removed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "book.xlsx")
        try Data(zip(parts)).write(to: url)
        return (await preflight(url, limits: ReadLimits(), log: QuietLog()), folder)
    }

    @Test func rowsAreReadFromTheSource() async throws {
        let (gate, folder) = try await book()
        defer { try? FileManager.default.removeItem(at: folder) }
        var names: [RemovedName] = []
        var bodies: [String] = []
        var links: [RemovedLink] = []
        // out of order, and positions the workbook does not have
        try RemovedList(names: [5, 1, 3, 2, 4, 90], links: [2, 0, 1, 7]).read(from: gate) { row in
            switch row {
            case .name(let name, let body):
                names.append(name)
                bodies.append(body.pieces.map { if case .text(let text) = $0 { text } else { "?" } }.joined())
            case .link(let link): links.append(link)
            }
        }
        #expect(names.map(\.name.value) == ["Lost", "Far", "Plain", "Quiet", "Macro"])
        #expect(names.map(\.index) == [1, 2, 3, 4, 5])
        #expect(names.map(\.group) == [.broken, .external, .ordinary, .hidden, .ordinary])
        #expect(names.map(\.isHidden) == [false, true, false, true, false])
        #expect(names.map(\.sheet) == [0, nil, nil, nil, nil])
        #expect(bodies == ["#REF!", "[2]D!$A$1", "1&2", "1", "1"])
        #expect(links.map(\.number) == [1, 2])
        #expect(links.map(\.address?.value) == [nil, "file:///C:/Far.xlsx"])
        #expect(links.allSatisfy { $0.size > 0 && $0.address?.sensitivity ?? .address == .address })
    }
}
