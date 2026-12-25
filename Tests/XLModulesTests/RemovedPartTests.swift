import Foundation
import Testing
import XLPackage

@testable import XLCore
@testable import XLModules

// A relationship that calls data a calculation chain, a thumbnail or printer settings: the modules do not offer to
// remove its target (PKG003Tests, META001Tests), and L1 refuses a copy made by a plan that does it all the same.

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

struct ForgedDeletion: Sendable, CustomTestStringConvertible {
    let fixture: String
    let part: String
    let rels: String
    let id: String
    /// nil: the part has no `Override` of its own.
    var hasOverride = true
    var testDescription: String { fixture }
}

@Suite struct RemovedPartTests {
    private static let workbook = "/xl/_rels/workbook.xml.rels"

    static let forged = [
        ForgedDeletion(
            fixture: "PKG-003/neg_calcchain_is_styles.xlsx", part: "/xl/styles.xml", rels: workbook, id: "rId2"),
        ForgedDeletion(
            fixture: "PKG-003/neg_calcchain_content.xlsx", part: "/xl/styles.xml", rels: workbook, id: "rId2"),
        ForgedDeletion(
            fixture: "PKG-003/neg_calcchain_content.xlsb", part: "/xl/calcChain.bin",
            rels: "/xl/_rels/workbook.bin.rels", id: "rId2"),
        ForgedDeletion(
            fixture: "PKG-003/neg_calcchain_untyped.xlsx", part: "/xl/calcChain.xml", rels: workbook, id: "rId2",
            hasOverride: false),
        ForgedDeletion(
            fixture: "PKG-003/pos_calcchain.xlsx", part: "/xl/worksheets/sheet1.xml", rels: workbook, id: "rId1"),
        ForgedDeletion(
            fixture: "META-001/neg_thumbnail_is_strings.xlsx", part: "/xl/sharedStrings.xml", rels: "/_rels/.rels",
            id: "rId4"),
        ForgedDeletion(
            fixture: "META-001/neg_printer_settings_is_strings.xlsx", part: "/xl/sharedStrings.xml",
            rels: "/xl/worksheets/_rels/sheet1.xml.rels", id: "rId1"),
        ForgedDeletion(
            fixture: "META-001/neg_thumbnail_content.xlsx", part: "/xl/sharedStrings.xml", rels: "/_rels/.rels",
            id: "rId4"),
        ForgedDeletion(
            fixture: "META-001/neg_printer_settings_content.xlsx", part: "/xl/sharedStrings.xml",
            rels: "/xl/worksheets/_rels/sheet1.xml.rels", id: "rId1"),
    ]

    @Test(arguments: forged)
    func l1StopsAPlanThatRemovesData(_ deletion: ForgedDeletion) async throws {
        #expect(try await isRefused(deletion, in: Fixtures.url(deletion.fixture)))
    }

    /// The type and the relationship both say printer settings.
    @Test func l1KnowsDataUnderTheNameOfPrinterSettings() async throws {
        let part = "xl/printerSettings/printerSettings1.bin"
        let deletion = ForgedDeletion(
            fixture: "META-001/pos_printer_settings.xlsx", part: "/" + part,
            rels: "/xl/worksheets/_rels/sheet1.xml.rels", id: "rId1")
        let device = "Printer".utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
        for (name, start) in disguises + [("DEVMODE", device)] {
            let book = try await rebuilt(Fixtures.url(deletion.fixture), part: part) { _ in
                start + [UInt8](repeating: 0, count: 600)
            }
            let isRefused = try await withFile(book, extension: "xlsx") { try await self.isRefused(deletion, in: $0) }
            #expect(isRefused == (name != "DEVMODE"), "\(name)")
        }
    }

    /// Two letters make no picture: the module does not offer such a part, and L1 does not let it go.
    @Test func aThumbnailOfTwoLetters() async throws {
        let deletion = ForgedDeletion(
            fixture: "META-001/pos_thumbnail.xlsx", part: "/docProps/thumbnail.jpeg", rels: "/_rels/.rels", id: "rId4",
            hasOverride: false)
        let header: [UInt8] = [54, 0, 0, 0, 0, 0, 0, 0, 54, 0, 0, 0, 40, 0, 0, 0]
        for (rest, isPicture) in [(header, true), (Array("W is what FzName says".utf8), false)] {
            let book = try await rebuilt(Fixtures.url(deletion.fixture), part: "docProps/thumbnail.jpeg") { _ in
                Array("BM".utf8) + rest + [UInt8](repeating: 0, count: 60)
            }
            try await withFile(book, extension: "xlsx") { url in
                #expect(try await isRefused(deletion, in: url) == !isPicture)
                let gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
                let context = try #require(gate.context)
                let output = try await MetadataOptimizer().propose(try #require(gate.package), context: context)
                #expect(output.opportunities.contains { $0.id.rawValue == "META-001.thumbnail" } == isPicture)
            }
        }
    }

    /// Whether L1 calls the part one that may not go.
    private func isRefused(_ deletion: ForgedDeletion, in source: URL) async throws -> Bool {
        let before = try Data(contentsOf: source)
        let gate = await preflight(source, limits: ReadLimits(), log: SilentLog())
        let part = PartName(rawValue: deletion.part)
        func cut(_ part: PartName, _ selector: ElementSelector) -> PartChange {
            PartChange(
                part: part, action: .edit([XMLEdit(selector: selector, removal: .element, expectedMatches: 1)]))
        }
        var changes = [
            PartChange(part: part, action: .delete),
            cut(PartName(rawValue: deletion.rels), .relationship(id: deletion.id)),
        ]
        if deletion.hasOverride { changes.append(cut(.contentTypes, .contentTypeOverride(part: part))) }
        let offered = OptimizationOpportunity(
            id: OpportunityID(rawValue: "PKG-003"), risk: .low, changeSet: ChangeSet(changes))
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = folder.appending(path: "copy.\(source.pathExtension)")
        let plan = try Planner(policy: gate.policy, opportunities: [offered]).plan(selection: [offered.id])
        var failures: [L1Failure] = []
        do {
            _ = try await Executor.execute(
                ExecutionRequest(
                    plan: plan, granted: Set(WriteConfirmation.allCases),
                    destination: .sibling(target, overwrite: false), source: source),
                source: gate, progress: NoExecutionProgress())
        } catch ExecutionError.validationFailed(let report) {
            failures = report.failures
            #expect(!failures.isEmpty)
        }
        #expect(FileManager.default.fileExists(atPath: target.path) == failures.isEmpty)
        #expect(try Data(contentsOf: source) == before)
        return failures.contains(L1Failure(.entrySet, .partNotRemovable, subjects: [.part(part)]))
    }
}

// The same for external links (design 4.2, K-1 and K-2): only a part that the type, the one relationship from the
// workbook and the root all call a link may go, and its `.rels` only with it.

private let schemas = "http://schemas.openxmlformats.org/"
private let link = PartName(rawValue: "/xl/externalLinks/externalLink1.xml")

private struct LinkBook {
    static let linkType = "spreadsheetml.externalLink+xml"
    static let linkRoot = "externalLink"

    /// What the workbook calls an external link.
    var target = link
    var type = Self.linkType
    var root = Self.linkRoot
    /// Another relationship to `target`, of the sheet.
    var secondUse: String?
    /// The relationship belongs to the sheet instead of the workbook.
    var isOfSheet = false

    private func rels(_ items: [(id: String, type: String, target: String)]) -> String {
        "<Relationships xmlns=\"\(schemas)package/2006/relationships\">"
            + items.map {
                "<Relationship Id=\"\($0.id)\" Type=\"\(schemas)officeDocument/2006/relationships/\($0.type)\" "
                    + "Target=\"\($0.target)\"\($0.type == "externalLinkPath" ? " TargetMode=\"External\"" : "")/>"
            }.joined() + "</Relationships>"
    }

    func bytes() -> [UInt8] {
        let main = "\(schemas)spreadsheetml/2006/main"
        let references = isOfSheet ? "" : "<externalReferences><externalReference r:id=\"L1\"/></externalReferences>"
        var parts = smallWorkbook(
            workbook: "<workbook xmlns=\"\(main)\" xmlns:r=\"\(schemas)officeDocument/2006/relationships\"><sheets>"
                + "<sheet name=\"S\" sheetId=\"1\" r:id=\"r1\"/></sheets>\(references)</workbook>",
            sheet: "<worksheet xmlns=\"\(main)\"><sheetData/></worksheet>")
        let prefix = "application/vnd.openxmlformats-officedocument."
        parts[0].data = Array(
            String(decoding: parts[0].data, as: UTF8.self).replacing(
                "</Types>",
                with: [
                    ("/xl/worksheets/sheet1.xml", "spreadsheetml.worksheet+xml"),
                    ("/xl/sharedStrings.xml", "spreadsheetml.sharedStrings+xml"), (target.rawValue, type),
                ].map { "<Override PartName=\"\($0.0)\" ContentType=\"\(prefix)\($0.1)\"/>" }.joined() + "</Types>"
            ).utf8)
        let own = [(id: "L1", type: "externalLink", target: target.rawValue)]
        parts[3] = PackagePart(
            "xl/_rels/workbook.xml.rels",
            rels(
                [
                    ("r1", "worksheet", "worksheets/sheet1.xml"), ("s1", "sharedStrings", "sharedStrings.xml"),
                ] + (isOfSheet ? [] : own)))
        let ofSheet = secondUse.map { [(id: "L2", type: $0, target: target.rawValue)] } ?? []
        parts += [
            PackagePart("xl/worksheets/_rels/sheet1.xml.rels", rels(ofSheet + (isOfSheet ? own : []))),
            PackagePart("xl/sharedStrings.xml", "<sst xmlns=\"\(main)\"/>"),
            PackagePart(String(target.rawValue.dropFirst()), "<\(root) xmlns=\"\(main)\"/>"),
            PackagePart(
                String(target.relationshipsPart.rawValue.dropFirst()),
                rels([("x1", "externalLinkPath", "Book1.xlsx")])),
        ]
        return zip(parts)
    }

    /// What LINK-001 would ask for.
    func changes() -> [PartChange] {
        func cut(_ selector: ElementSelector) -> PartAction {
            .edit([XMLEdit(selector: selector, removal: .element, expectedMatches: 1)])
        }
        let owner = PartName(rawValue: isOfSheet ? "/xl/worksheets/sheet1.xml" : "/xl/workbook.xml")
        var changes = [
            PartChange(part: target, action: .delete),
            PartChange(part: target.relationshipsPart, action: .delete),
            PartChange(part: owner.relationshipsPart, action: cut(.relationship(id: "L1"))),
            PartChange(part: .contentTypes, action: cut(.contentTypeOverride(part: target))),
        ]
        if !isOfSheet {
            let edit = FormulaPartEdit(links: IndexedCut(total: 1, indices: [0]))
            changes.append(PartChange(part: owner, action: .editFormulas(edit)))
        }
        return changes
    }

    /// The failures of L1, empty if the copy was written.
    func failures(_ changes: [PartChange]) async throws -> [L1Failure] {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appending(path: "source.xlsx")
        let target = folder.appending(path: "copy.xlsx")
        try Data(bytes()).write(to: source)
        let before = try Data(contentsOf: source)
        let gate = await preflight(source, limits: ReadLimits(), log: SilentLog())
        #expect(gate.policy.writeBlockers.isEmpty)
        // as if the Planner had made it: it lets no module do most of this
        let plan = ExecutionPlan(
            selected: [], changes: changes.map { PlannedChange(part: $0.part, action: $0.action, contributions: []) },
            scope: .full, requiredConfirmations: [])
        var failures: [L1Failure] = []
        do {
            _ = try await Executor.execute(
                ExecutionRequest(
                    plan: plan, granted: Set(WriteConfirmation.allCases),
                    destination: .sibling(target, overwrite: false), source: source),
                source: gate, progress: NoExecutionProgress())
        } catch ExecutionError.validationFailed(let report) {
            failures = report.failures
            #expect(!failures.isEmpty)
        }
        #expect(FileManager.default.fileExists(atPath: target.path) == failures.isEmpty)
        #expect(try Data(contentsOf: source) == before)
        return failures
    }
}

@Suite struct RemovedLinkTests {
    private func notRemovable(_ parts: PartName...) -> L1Failure {
        L1Failure(.entrySet, .partNotRemovable, subjects: parts.map { .part($0) })
    }

    @Test func aLinkGoesWithItsRelationships() async throws {
        let book = LinkBook()
        #expect(try await book.failures(book.changes()) == [])
    }

    @Test func aPartThatIsNoLinkStays() async throws {
        let sheetType = "spreadsheetml.worksheet+xml"
        let stylesType = "spreadsheetml.styles+xml"
        let second = PartName(rawValue: "/xl/worksheets/sheet2.xml")
        let styles = PartName(rawValue: "/xl/styles.xml")
        let books = [
            // the relationship lies; then the content type too; then only one of them
            LinkBook(target: second, type: sheetType, root: "worksheet"),
            LinkBook(target: second, root: "worksheet"),
            LinkBook(target: styles, type: stylesType, root: "styleSheet"),
            LinkBook(target: styles, root: "styleSheet"),
            LinkBook(type: sheetType),
        ]
        for book in books {
            let found = try await book.failures(book.changes())
            #expect(
                found.contains(notRemovable(book.target, book.target.relationshipsPart)), "\(book.type) \(book.root)")
        }
    }

    @Test func aLinkWithAnotherUseStays() async throws {
        for kind in ["externalLink", "oleObject"] {
            let book = LinkBook(secondUse: kind)
            #expect(
                try await book.failures(book.changes()).contains(notRemovable(link, link.relationshipsPart)), "\(kind)")
            // and when the plan cuts the second relationship as well
            let second = XMLEdit(selector: .relationship(id: "L2"), removal: .element, expectedMatches: 1)
            let rels = PartName(rawValue: "/xl/worksheets/_rels/sheet1.xml.rels")
            let all = book.changes() + [PartChange(part: rels, action: .edit([second]))]
            #expect(try await book.failures(all) == [notRemovable(link, link.relationshipsPart)], "\(kind)")
        }
        let ofSheet = LinkBook(isOfSheet: true)
        #expect(try await ofSheet.failures(ofSheet.changes()) == [notRemovable(link, link.relationshipsPart)])
    }

    @Test func relationshipsGoOnlyWithTheLink() async throws {
        let book = LinkBook()
        let found = try await book.failures([PartChange(part: link.relationshipsPart, action: .delete)])
        #expect(found.contains(notRemovable(link.relationshipsPart)))
        #expect(
            found.contains(L1Failure(.opcIntegrity, .declarationLost, subjects: [.part(link.relationshipsPart)])))
        let sheetRels = PartName(rawValue: "/xl/worksheets/_rels/sheet1.xml.rels")
        #expect(
            try await book.failures([PartChange(part: sheetRels, action: .delete)]) == [notRemovable(sheetRels)])
        // the link goes and leaves them behind
        let left = try await book.failures(book.changes().filter { $0.part != link.relationshipsPart })
        #expect(left == [L1Failure(.opcIntegrity, .newOrphan, subjects: [.part(link.relationshipsPart)])])
    }

    @Test func theOverrideOfAnotherPartStays() async throws {
        let book = LinkBook()
        let strings = PartName(rawValue: "/xl/sharedStrings.xml")
        let other = XMLEdit(selector: .contentTypeOverride(part: strings), removal: .element, expectedMatches: 1)
        let wrong = PartChange(part: .contentTypes, action: .edit([other]))
        let found = try await book.failures(book.changes().map { $0.part == .contentTypes ? wrong : $0 })
        #expect(found.contains(L1Failure(.opcIntegrity, .declarationLost, subjects: [.part(.contentTypes)])))
        #expect(found.contains(L1Failure(.opcIntegrity, .overrideWithoutPart, subjects: [.part(link)])))
    }
}
