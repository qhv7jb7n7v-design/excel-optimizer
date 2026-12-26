import Crypto
import Foundation
import Testing

@testable import XLCore
@testable import XLPackage

// L1 of a copy with corrected content (ADR-0015; design 7.1): the copy a correct writer makes passes, and for every
// rule there is a copy, or a plan, that breaks it. The other two entries of L1 are in their own files.

private let main = "http://schemas.openxmlformats.org/"
private let types = "application/vnd.openxmlformats-officedocument.spreadsheetml."
private let office = "\(main)officeDocument/2006/relationships"
private let sheetML = "\(main)spreadsheetml/2006/main"

private func link(_ id: String, _ type: String, _ target: String, external: Bool = false) -> String {
    #"<Relationship Id="\#(id)" Type="\#(office)/\#(type)" Target="\#(target)"\#(external ? #" TargetMode="External""# : "")/>"#
}

private func override(_ part: String, _ type: String) -> String {
    #"<Override PartName="\#(part)" ContentType="\#(type)"/>"#
}

private let chainLink = link("r2", "calcChain", "calcChain.xml")
private let themeLink = link("r3", "theme", "theme/theme1.xml")
private let lostLink = link("r4", "worksheet", "worksheets/sheet9.xml")
private let foundLink = link("r4", "worksheet", "worksheets/sheet2.xml")
private let webLink = link("r5", "hyperlink", "https://example.com/", external: true)
private let chainType = override("/xl/calcChain.xml", types + "calcChain+xml")
private let themeType = override("/xl/theme/theme1.xml", "application/vnd.openxmlformats-officedocument.theme+xml")
private let sheetType = override("/xl/worksheets/sheet1.xml", types + "worksheet+xml")
private let formula = "<f>1+1</f>"

private let contentTypes = "[Content_Types].xml"
private let workbook = "xl/workbook.xml"
private let links = "xl/_rels/workbook.xml.rels"
private let sheet = "xl/worksheets/sheet1.xml"
private let second = "xl/worksheets/sheet2.xml"
private let chain = "xl/calcChain.xml"

private func part(_ name: String) -> PartName { PartName(rawValue: "/" + name) }

private func failure(_ check: L1Check, _ reason: L1Reason, _ names: String...) -> L1Failure {
    L1Failure(check, reason, subjects: names.map { .part(part($0)) })
}

/// A package as names and texts, in the order of the archive.
private struct Book: Sendable {
    var parts: [(name: String, text: String)]

    /// The theme is not in the file, the second sheet has lost its part, and there is a calculation chain.
    static let damaged = Book(parts: [
        (
            contentTypes,
            #"<Types xmlns="\#(main)package/2006/content-types"><Default Extension="xml" ContentType="application/xml"/>"#
                + #"<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>"#
                + override("/xl/workbook.xml", types + "sheet.main+xml") + sheetType
                + override("/xl/worksheets/sheet2.xml", types + "worksheet+xml") + themeType + chainType + "</Types>"
        ),
        ("_rels/.rels", list(link("r1", "officeDocument", "xl/workbook.xml"))),
        (
            workbook,
            #"<workbook xmlns="\#(sheetML)" xmlns:r="\#(office)"><sheets><sheet name="A" sheetId="1" r:id="r1"/>"#
                + #"<sheet name="B" sheetId="2" r:id="r4"/></sheets></workbook>"#
        ),
        (links, list(link("r1", "worksheet", "worksheets/sheet1.xml") + chainLink + themeLink + lostLink + webLink)),
        (sheet, worksheet(#"<c r="A1">\#(formula)<v>2</v></c>"#)),
        (second, worksheet(#"<c r="A1"><v>7</v></c>"#)),
        (chain, #"<calcChain xmlns="\#(sheetML)"><c r="A1" i="1"/></calcChain>"#),
    ])

    /// What a correct writer makes of `damaged`.
    static let corrected = damaged.with {
        $0.replace(contentTypes, themeType)
        $0.replace(contentTypes, chainType)
        $0.replace(links, chainLink)
        $0.replace(links, themeLink)
        $0.replace(links, lostLink, foundLink)
        $0.replace(sheet, formula)
        $0.remove(chain)
    }

    static func list(_ links: String) -> String {
        #"<Relationships xmlns="\#(main)package/2006/relationships">\#(links)</Relationships>"#
    }

    static func worksheet(_ cells: String) -> String {
        #"<worksheet xmlns="\#(sheetML)" xmlns:r="\#(office)"><sheetData><row r="1">\#(cells)</row></sheetData></worksheet>"#
    }

    func with(_ change: (inout Book) -> Void) -> Book {
        var copy = self
        change(&copy)
        return copy
    }

    mutating func replace(_ name: String, _ old: String, _ new: String = "") {
        guard let index = parts.firstIndex(where: { $0.name == name }), parts[index].text.contains(old) else {
            Issue.record("\(old) is not in \(name)")
            return
        }
        parts[index].text = parts[index].text.replacing(old, with: new, maxReplacements: 1)
    }

    mutating func remove(_ name: String) { parts.removeAll { $0.name == name } }

    /// The parts of `edited` are deflated anew, as the writer does it; the others stay stored.
    func bytes(edited: Set<String> = []) -> [UInt8] {
        zip(
            parts.map { name, text in
                var entry = PackagePart(name, text)
                guard edited.contains(name) else { return entry }
                entry.crc = UInt32(truncatingIfNeeded: crc32(entry.data))
                entry.declaredSize = entry.data.count
                entry.data = entry.data.withUnsafeBytes { Deflater.compress($0) }
                entry.method = 8
                return entry
            })
    }
}

private let editedNames: Set<String> = [contentTypes, links, sheet]

private func check(
    _ copy: Book = .corrected, of source: Book = .damaged, edited: Set<String> = editedNames,
    chain gone: String? = chain,
    extension fileExtension: String = "xlsx", digest: String? = nil, damage: (inout [UInt8]) throws -> Void = { _ in }
) async throws -> [L1Failure] {
    let sourceBytes = source.bytes()
    var copyBytes = copy.bytes(edited: edited)
    try damage(&copyBytes)
    return try await withFile(sourceBytes, extension: fileExtension) { sourceURL in
        try await withFile(copyBytes, extension: "tmp") { copyURL in
            let opened = await preflight(sourceURL, limits: ReadLimits(), log: QuietLog())
            let sha256 = SHA256.hash(data: Data(sourceBytes)).map { String(format: "%02x", $0) }.joined()
            return try L1Validator.validate(
                result: try ReadOnlyFile(url: copyURL), source: opened, sourceSHA256: digest ?? sha256,
                content: ContentL1Plan(edited: Set(edited.map(part)), calculationChain: gone.map(part))
            ).failures
        }
    }
}

@Suite struct L1ContentTests {
    // MARK: what is right

    @Test func theSourceIsRefusedByTheOtherEntriesForItsRelationships() async throws {
        try await withFile(Book.damaged.bytes(), extension: "xlsx") { url in
            let opened = await preflight(url, limits: ReadLimits(), log: QuietLog())
            #expect(opened.policy.writeBlockers == [.brokenRelationship])
        }
    }

    @Test func theCorrectCopyPasses() async throws {
        #expect(try await check() == [])
    }

    @Test func aCopyWithoutTheChainAlonePasses() async throws {
        let source = Book.damaged.with {
            $0.replace(contentTypes, themeType)
            $0.replace(links, themeLink)
            $0.replace(links, lostLink, foundLink)
        }
        #expect(try await check(of: source) == [])
    }

    @Test func aRelationshipThatWasNotThereMayBindALostSheet() async throws {
        let source = Book.damaged.with { $0.replace(links, lostLink) }
        #expect(try await check(of: source) == [])
    }

    @Test("A relationship without an id of its own may get one", arguments: ["", "rId7"])
    func aRelationshipMayGetItsOwnID(_ id: String) async throws {
        func link(_ id: String, _ target: String) -> String {
            foundLink.replacing(#/Id="[^"]*"/#, with: "Id=\"\(id)\"")
                .replacing(#/Target="[^"]*"/#, with: "Target=\"\(target)\"")
        }
        let twins = link(id, "https://example.com/a") + link(id, "https://example.com/b")
        func outside(_ text: String) -> String { text.replacing("/>", with: " TargetMode=\"External\"/>") }
        let source = Book.damaged.with { $0.replace(links, "</Relationships>", outside(twins) + "</Relationships>") }
        func failures(_ first: String, _ second: String) async throws -> [L1Failure] {
            let better = outside(link(first, "https://example.com/a") + link(second, "https://example.com/b"))
            return try await check(
                Book.corrected.with { $0.replace(links, "</Relationships>", better + "</Relationships>") }, of: source)
        }
        #expect(try await failures("rId98", "rId99") == [])
        #expect(try await !failures("rId98", "rId98").isEmpty)
        #expect(try await !failures("rId98", "r1").isEmpty)
    }

    @Test func aCopyThatKeepsItsChainPasses() async throws {
        let copy = Book.corrected.with {
            $0.replace(contentTypes, "</Types>", chainType + "</Types>")
            $0.replace(links, foundLink, chainLink + foundLink)
            $0.parts.append(Book.damaged.parts[6])
        }
        #expect(try await check(copy, chain: nil) == [])
    }

    // MARK: L1-1, the blockers

    @Test func aBrokenRelationshipThatStaysIsCaught() async throws {
        let copy = Book.corrected.with { $0.replace(links, foundLink, themeLink + foundLink) }
        #expect(
            try await check(copy) == [
                failure(.packageReadable, .newWriteBlocker),
                failure(.opcIntegrity, .brokenRelationship, "xl/theme/theme1.xml"),
            ])
    }

    @Test func aRelationshipLedToAnotherMissingPartIsCaught() async throws {
        let copy = Book.corrected.with { $0.replace(links, "sheet2.xml", "sheet8.xml") }
        let found = try await check(copy)
        #expect(found.contains(failure(.packageReadable, .newWriteBlocker)))
        #expect(found.contains(failure(.opcIntegrity, .brokenRelationship, "xl/worksheets/sheet8.xml")))
        #expect(found.contains(failure(.editedParts, .modelDiffers, links)))
    }

    /// The sheet that comes back has a space in the name of its part: Excel opens no such workbook.
    @Test func aNewBlockerIsCaught() async throws {
        func spaced(_ book: Book) -> Book {
            book.with {
                $0.parts[5].name = "xl/worksheets/sheet 2.xml"
                $0.replace(contentTypes, "sheet2.xml", "sheet 2.xml")
            }
        }
        let copy = spaced(.corrected).with { $0.replace(links, "sheet2.xml", "sheet 2.xml") }
        #expect(try await check(copy, of: spaced(.damaged)) == [failure(.packageReadable, .newWriteBlocker)])
    }

    @Test func aPartWithoutContentTypeIsNeverLetThrough() async throws {
        let extra = ("xl/extra.bin", "0")
        let source = Book.damaged.with { $0.parts.append(extra) }
        let copy = Book.corrected.with { $0.parts.append(extra) }
        #expect(
            try await check(copy, of: source) == [
                failure(.packageReadable, .newWriteBlocker), failure(.packageReadable, .sourceUnavailable),
                failure(.opcIntegrity, .partWithoutContentType, "xl/extra.bin"),
            ])
    }

    @Test func aSourceWithAnotherBlockerIsRefused() async throws {
        #expect(try await check(extension: "xlsm") == [failure(.packageReadable, .sourceUnavailable)])
    }

    @Test func aBinaryWorkbookIsRefused() async throws {
        func binary(_ book: Book) -> Book {
            book.with {
                $0.replace(
                    contentTypes, types + "sheet.main+xml", "application/vnd.ms-excel.sheet.binary.macroEnabled.main")
            }
        }
        let found = try await check(binary(.corrected), of: binary(.damaged), extension: "xlsb")
        #expect(found.contains(failure(.packageReadable, .sourceUnavailable)))
    }

    @Test func anotherKindIsCaught() async throws {
        let copy = Book.corrected.with { $0.replace(contentTypes, "sheet.main+xml", "template.main+xml") }
        #expect(
            try await check(copy) == [
                failure(.packageReadable, .kindChanged), failure(.packageReadable, .newWriteBlocker),
                failure(.editedParts, .modelDiffers, contentTypes),
                failure(.opcIntegrity, .declarationLost, contentTypes),
            ])
    }

    @Test func aTruncatedCopyIsCaught() async throws {
        #expect(try await check { $0.removeLast(30) } == [failure(.packageReadable, .zipStructure)])
    }

    // MARK: L1-3, the set of parts

    @Test func anyOtherPartMustStay() async throws {
        let extra = ("xl/notes.xml", "<a/>")
        let source = Book.damaged.with { $0.parts.append(extra) }
        #expect(try await check(of: source) == [failure(.entrySet, .missingEntry, "xl/notes.xml")])
    }

    @Test func aPartThatIsNoChainMayNotBeDeletedAsOne() async throws {
        let extra = ("xl/notes.xml", "<a/>")
        let source = Book.damaged.with { $0.parts.append(extra) }
        let copy = source.with { book in
            for (name, text) in Book.corrected.parts where editedNames.contains(name) {
                if let index = book.parts.firstIndex(where: { $0.name == name }) { book.parts[index].text = text }
            }
            book.replace(contentTypes, "</Types>", chainType + "</Types>")
            book.replace(links, foundLink, chainLink + foundLink)
            book.remove("xl/notes.xml")
        }
        #expect(
            try await check(copy, of: source, chain: "xl/notes.xml") == [
                failure(.entrySet, .partNotRemovable, "xl/notes.xml")
            ])
    }

    /// The type, the relationship and the plan say chain; the content does not.
    @Test func aChainByNameAloneIsNotRemovable() async throws {
        let source = Book.damaged.with { $0.parts[6].text = #"<sst xmlns="\#(sheetML)"/>"# }
        #expect(try await check(of: source) == [failure(.entrySet, .partNotRemovable, chain)])
    }

    @Test func aChainThatIsAlsoSomethingElseIsNotRemovable() async throws {
        let other = link("r8", "sharedStrings", "calcChain.xml")
        let source = Book.damaged.with { $0.replace(links, webLink, webLink + other) }
        #expect(try await check(of: source) == [failure(.entrySet, .partNotRemovable, chain)])
    }

    @Test func aChainGoneWithoutAWordIsCaught() async throws {
        let found = try await check(chain: nil)
        #expect(found.contains(failure(.entrySet, .missingEntry, chain)))
        #expect(found.contains(failure(.opcIntegrity, .declarationLost, links)))
        #expect(found.contains(failure(.opcIntegrity, .declarationLost, contentTypes)))
    }

    @Test func aChainThatStaysIsCaught() async throws {
        let copy = Book.corrected.with { $0.parts.append(Book.damaged.parts[6]) }
        #expect(
            try await check(copy) == [
                failure(.entrySet, .unexpectedEntry, chain), failure(.opcIntegrity, .newOrphan, chain),
            ])
    }

    @Test func aRelationshipLeftToTheChainIsCaught() async throws {
        let copy = Book.corrected.with { $0.replace(links, foundLink, chainLink + foundLink) }
        #expect(
            try await check(copy) == [
                failure(.packageReadable, .newWriteBlocker), failure(.opcIntegrity, .brokenRelationship, chain),
            ])
    }

    @Test func anOverrideLeftToTheChainIsCaught() async throws {
        let copy = Book.corrected.with { $0.replace(contentTypes, "</Types>", chainType + "</Types>") }
        #expect(try await check(copy) == [failure(.opcIntegrity, .overrideWithoutPart, chain)])
    }

    @Test func aNewPartIsCaught() async throws {
        let copy = Book.corrected.with { $0.parts.append(("xl/new.xml", "<a/>")) }
        #expect(
            try await check(copy) == [
                failure(.entrySet, .unexpectedEntry, "xl/new.xml"), failure(.opcIntegrity, .newOrphan, "xl/new.xml"),
            ])
    }

    @Test func anotherOrderIsCaught() async throws {
        let copy = Book.corrected.with { $0.parts.swapAt(2, 5) }
        #expect(
            try await check(copy) == [
                failure(.entrySet, .centralOrderChanged), failure(.entrySet, .physicalOrderChanged),
            ])
    }

    // MARK: L1-2, L1-4, L1-8, the bytes

    @Test func anUntouchedPartThatDiffersIsCaught() async throws {
        let copy = Book.corrected.with { $0.replace(second, "<v>7</v>", "<v>8</v>") }
        #expect(
            try await check(copy) == [
                failure(.untouchedBytes, .bytesDiffer, second), failure(.untouchedBytes, .centralRecordDiffers, second),
            ])
    }

    @Test func aDamagedStreamOfAnEditedPartIsCaught() async throws {
        let found = try await check { bytes in
            let name = Array(sheet.utf8)
            let at = try #require(bytes.indices.first { bytes[$0...].starts(with: name) })
            bytes[at + name.count + 40] ^= 0x10
        }
        #expect(found.contains { $0.check == .partCRC && $0.subjects == [.part(part(sheet))] })
        #expect(found.contains { $0.check == .editedParts && $0.subjects == [.part(part(sheet))] })
    }

    @Test func anotherHeaderFieldOfAnEditedPartIsCaught() async throws {
        let found = try await check { bytes in
            // the external attributes stand eight bytes before the name in the directory
            let name = Array(sheet.utf8)
            let at = try #require(bytes.indices.last { bytes[$0...].starts(with: name) })
            bytes[at - 8] = 0x20
        }
        #expect(found == [failure(.editedParts, .headerFieldsDiffer, sheet)])
    }

    @Test func aChangedSourceIsCaught() async throws {
        #expect(
            try await check(digest: String(repeating: "0", count: 64)) == [failure(.sourceUnchanged, .digestDiffers)])
    }

    // MARK: L1-6, an edited part is still the part it was

    @Test func malformedXMLIsCaught() async throws {
        let copy = Book.corrected.with { $0.replace(sheet, "</row>") }
        #expect(try await check(copy) == [failure(.editedParts, .malformedXML, sheet)])
    }

    @Test func anotherRootIsCaught() async throws {
        let copy = Book.corrected.with {
            $0.replace(sheet, "<worksheet", "<chartsheet")
            $0.replace(sheet, "</worksheet", "</chartsheet")
        }
        #expect(try await check(copy) == [failure(.editedParts, .rootChanged, sheet)])
    }

    /// Such a part is copied as it is, with whatever is in it.
    @Test func aPartThatIsNoXMLMayNotBeEdited() async throws {
        let source = Book.damaged.with { $0.replace(sheet, "</row>") }
        #expect(try await check(of: source) == [failure(.editedParts, .sourceUnreadable, sheet)])
    }

    @Test func aPlanOfAnUnknownPartIsRefused() async throws {
        #expect(
            try await check(edited: editedNames.union(["xl/none.xml"])) == [
                failure(.editedParts, .sourceUnreadable, "xl/none.xml")
            ])
        #expect(
            try await check(edited: editedNames.union([chain])) == [failure(.editedParts, .sourceUnreadable, chain)])
    }

    // MARK: relationships

    @Test(arguments: [webLink, link("r1", "worksheet", "worksheets/sheet1.xml")])
    func aLiveRelationshipMayNotGo(_ live: String) async throws {
        let found = try await check(Book.corrected.with { $0.replace(links, live) })
        #expect(found.contains(failure(.opcIntegrity, .declarationLost, links)))
    }

    /// The id and the part are there as before, so no other rule sees it.
    @Test func aLiveRelationshipMayNotChange() async throws {
        let source = Book.damaged.with {
            $0.replace(links, "</Rel", link("r6", "sharedStrings", "a.xml") + "</Rel")
            $0.parts.append(("xl/a.xml", "<a/>"))
            $0.replace(links, "</Rel", link("r7", "comments", "a.xml") + "</Rel")
        }
        func copy(_ change: (inout Book) -> Void) -> Book {
            Book.corrected.with {
                $0.replace(
                    links, "</Rel", link("r6", "sharedStrings", "a.xml") + link("r7", "comments", "a.xml") + "</Rel")
                $0.parts.append(("xl/a.xml", "<a/>"))
                change(&$0)
            }
        }
        #expect(try await check(copy { _ in }, of: source) == [])
        let expected = [
            failure(.editedParts, .modelDiffers, links), failure(.opcIntegrity, .declarationLost, links),
        ]
        #expect(
            try await check(copy { $0.replace(links, "relationships/comments", "relationships/other") }, of: source)
                == expected)
        #expect(
            try await check(copy { $0.replace(links, "https://example.com/", "https://example.org/") }, of: source)
                == expected)
        #expect(
            try await check(
                copy {
                    $0.replace(links, link("r7", "comments", "a.xml"), link("r7", "comments", "worksheets/sheet1.xml"))
                },
                of: source) == expected)
    }

    /// The graph calls it missing, but the file has it under another spelling: its content is not lost.
    @Test(arguments: ["my%20theme.xml", "MY%20THEME.xml#a", #"..\xl\my theme.xml"#])
    func aRelationshipToAPartOfAnotherSpellingMayNotGo(_ target: String) async throws {
        func book(_ book: Book) -> Book { book.with { $0.parts.append(("xl/my theme.xml", "<a/>")) } }
        let source = book(.damaged).with { $0.replace(links, "theme/theme1.xml", target) }
        #expect(try await check(book(.corrected), of: source) == [failure(.opcIntegrity, .declarationLost, links)])
        let typed = book(.damaged).with { $0.replace(contentTypes, "/xl/theme/theme1.xml", "/xl/my%20theme.xml") }
        #expect(
            try await check(book(.corrected), of: typed) == [failure(.opcIntegrity, .declarationLost, contentTypes)])
    }

    @Test(arguments: [
        link("r9", "hyperlink", "https://example.com/new", external: true),  // to the world
        link("r9", "worksheet", "worksheets/sheet1.xml"),  // to a sheet that has its owner
        link("r9", "sharedStrings", "worksheets/sheet2.xml"),  // not as a sheet
        link("r1", "worksheet", "worksheets/sheet2.xml"),  // an id that is taken
    ])
    func noOtherRelationshipMayBeAdded(_ new: String) async throws {
        let copy = Book.corrected.with { $0.replace(links, webLink, webLink + new) }
        #expect(try await check(copy).contains(failure(.editedParts, .modelDiffers, links)))
    }

    @Test func aListOfRelationshipsThatCannotBeReadIsCaught() async throws {
        let copy = Book.corrected.with { $0.replace(links, #" Id="r5""#) }
        #expect(try await check(copy).contains(failure(.editedParts, .resultUnreadable, links)))
    }

    @Test func onlyTheWorkbookMayBindASheet() async throws {
        let copy = Book.corrected.with {
            $0.replace("_rels/.rels", "</Rel", link("r2", "worksheet", "xl/worksheets/sheet2.xml") + "</Rel")
        }
        #expect(
            try await check(copy, edited: editedNames.union(["_rels/.rels"])) == [
                failure(.editedParts, .modelDiffers, "_rels/.rels")
            ])
    }

    /// The relationship to nowhere is gone, and the sheet that needs it still asks for it.
    @Test func anIdThatIsStillNamedIsCaught() async throws {
        let copy = Book.corrected.with { $0.replace(links, foundLink) }
        #expect(try await check(copy) == [failure(.opcIntegrity, .removedIdReferenced, workbook)])
    }

    // MARK: content types

    @Test func theTypeOfAPartThatStaysMayNotGo() async throws {
        let copy = Book.corrected.with { $0.replace(contentTypes, sheetType) }
        #expect(try await check(copy) == [failure(.opcIntegrity, .declarationLost, contentTypes)])
    }

    @Test(arguments: [
        ("</Types>", override("/xl/new.xml", "application/xml") + "</Types>"),
        ("application/xml", "text/xml"),
    ])
    func noTypeMayBeAddedOrChanged(_ old: String, _ new: String) async throws {
        let copy = Book.corrected.with { $0.replace(contentTypes, old, new) }
        #expect(try await check(copy).contains(failure(.editedParts, .modelDiffers, contentTypes)))
    }

    @Test func aCancelledCheckThrows() async throws {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await check()
        }
        await #expect(throws: L1ValidationError.cancelled) { try await task.value }
    }
}
