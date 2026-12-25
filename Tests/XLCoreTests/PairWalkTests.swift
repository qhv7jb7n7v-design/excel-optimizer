import Foundation
import Testing

@testable import XLCore
@testable import XLPackage

// Where two versions of a workbook differ (design_content-changes, section 4). Every test of a pair also rebuilds the
// copy from the source and the changes found, by code of its own: a byte that differs and was not found would show.

private let sheetPart = PartName(rawValue: "/xl/worksheets/sheet1.xml")
private let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"

private func books(_ old: [PackagePart], _ new: [PackagePart]) throws -> PairedBooks {
    let file = ReadOnlyFile(bytes: zip(old))
    let limits = ReadLimits()
    let package = ZipPackage(
        file: file, index: try ZipArchiveReader.read(file, limits: limits), limits: limits,
        budget: DecompressionBudget(limit: limits.maxTotalUncompressedBytes))
    return try PairedBooks(source: package, copy: ReadOnlyFile(bytes: zip(new)), limits: limits)
}

private func part(_ name: String, _ data: [UInt8]) -> PackagePart {
    var part = PackagePart(name, "")
    part.data = data
    return part
}

private func text(_ bytes: [UInt8]) -> String { String(decoding: bytes, as: UTF8.self) }

/// The text of a part, as the walk sees it.
private func wholeText(_ part: PartName, _ package: L2Package) throws -> [UInt8] {
    let view = XMLUTF8View(try package.stream(part))
    var (bytes, buffer): ([UInt8], [UInt8]) = ([], [UInt8](repeating: 0, count: 1 << 16))
    while true {
        let count = try view.fill(&buffer)
        if count == 0 { return bytes }
        bytes += buffer[..<count]
    }
}

/// The changes with their bytes, after a check that they are all there is: the source with them put in is the copy.
private func changes(
    _ pair: PartPair, in books: PairedBooks, sourceLocation: SourceLocation = #_sourceLocation
) throws -> [ChangedStretches] {
    let old = try wholeText(pair.part, books.source)
    let new = try wholeText(pair.part, books.copy)
    #expect(pair.source.stretches.last?.end == Int64(old.count), sourceLocation: sourceLocation)
    #expect(pair.copy.stretches.last?.end == Int64(new.count), sourceLocation: sourceLocation)
    var found: [ChangedStretches] = []
    try pair.forEachChange(in: books) { found.append($0) }
    #expect(found.map(\.index) == Array(pair.changes.indices), sourceLocation: sourceLocation)

    var rebuilt: [UInt8] = []
    var passed = 0  // of the source
    for change in found {
        #expect(change.source.flatMap(\.bytes) != change.copy.flatMap(\.bytes), sourceLocation: sourceLocation)
        let place = pair.changes[change.index].source
        let start = Int(pair.source.start(of: place.lowerBound))
        #expect(start >= passed, sourceLocation: sourceLocation)
        rebuilt += old[passed..<start]
        for stretch in change.copy {
            #expect(stretch.offset == Int64(rebuilt.count), sourceLocation: sourceLocation)
            rebuilt += stretch.bytes
        }
        passed = start + change.source.reduce(0) { $0 + $1.bytes.count }
        #expect(old[start..<passed].elementsEqual(change.source.flatMap(\.bytes)), sourceLocation: sourceLocation)
    }
    rebuilt += old[passed...]
    #expect(rebuilt == new, sourceLocation: sourceLocation)
    return found
}

/// Both versions as the first sheet of a small workbook.
private func compare(
    _ old: [UInt8], _ new: [UInt8], _ limits: PairWalk.Limits = PairWalk.Limits(),
    sourceLocation: SourceLocation = #_sourceLocation
) async throws -> (pair: PartPair, changes: [ChangedStretches]) {
    let rest = smallWorkbook().dropLast()
    let books = try books(
        rest + [part("xl/worksheets/sheet1.xml", old)], rest + [part("xl/worksheets/sheet1.xml", new)])
    let entries = try books.differences()
    #expect(entries.count == (old == new ? 0 : 1), sourceLocation: sourceLocation)
    if let entry = entries.first {
        #expect(entry.part == sheetPart && entry.content == .different, sourceLocation: sourceLocation)
    }
    let pair = try await PairWalk.compare(sheetPart, in: books, limits)
    #expect(pair.isSame == (old == new), sourceLocation: sourceLocation)
    return (pair, try changes(pair, in: books, sourceLocation: sourceLocation))
}

private func compare(
    _ old: String, _ new: String, _ limits: PairWalk.Limits = PairWalk.Limits(),
    sourceLocation: SourceLocation = #_sourceLocation
) async throws -> [ChangedStretches] {
    try await compare(Array(old.utf8), Array(new.utf8), limits, sourceLocation: sourceLocation).changes
}

/// `old/new` of every change, for a short comparison.
private func shown(_ changes: [ChangedStretches]) -> [String] {
    changes.map {
        "\($0.source.map { text($0.bytes) }.joined(separator: "¦"))→\($0.copy.map { text($0.bytes) }.joined(separator: "¦"))"
    }
}

private func row(_ number: Int, _ value: String = "1") -> String {
    "<row r=\"\(number)\"><c r=\"A\(number)\"><v>\(value)</v></c></row>"
}

private func sheet(_ rows: [String], before: String = "", after: String = "") -> String {
    "<worksheet xmlns=\"\(main)\">\(before)<sheetData>\(rows.joined())</sheetData>\(after)</worksheet>"
}

private func reason(_ body: () async throws -> Void) async -> PairWalkError? {
    do {
        try await body()
        return nil
    } catch {
        return error as? PairWalkError
    }
}

// MARK: - entries

@Suite struct PairedEntriesTests {
    @Test func sameBooksHaveNoDifferences() throws {
        let parts = smallWorkbook() + [PackagePart("xl/media/", ""), part("xl/vbaProject.bin", [0, 1, 2, 255])]
        #expect(try books(parts, parts).differences().isEmpty)
    }

    /// Whatever its type, its path and whether anything leads to it.
    @Test func everyEntryIsCompared() throws {
        let old =
            smallWorkbook() + [
                part("xl/vbaProject.bin", [0, 1, 2]), PackagePart("xl/calcChain.xml", "<a/>"),
                PackagePart("[trash]/0000.dat", "x"), PackagePart("empty/", ""), PackagePart("odd name", "x"),
                PackagePart("Case.xml", "<a/>"),
            ]
        var new = old.filter { $0.name != "xl/calcChain.xml" && $0.name != "empty/" }
        new = new.map { entry in
            switch entry.name {
            case "xl/vbaProject.bin": part(entry.name, [0, 1, 3])
            case "odd name": PackagePart(entry.name, "y")
            case "Case.xml": PackagePart("case.xml", "<a/>")
            default: entry
            }
        }
        new += [PackagePart("xl/new.xml", "<a/>"), PackagePart("more/", "")]
        let found = try books(old, new).differences()
        #expect(
            found.map { "\($0.sourceName ?? "-") \($0.copyName ?? "-") \($0.content)" } == [
                "xl/vbaProject.bin xl/vbaProject.bin different", "xl/calcChain.xml - onlyInSource",
                "empty/ - onlyInSource", "odd name odd name different", "Case.xml case.xml same",
                "- xl/new.xml onlyInCopy", "- more/ onlyInCopy",
            ])
    }

    /// The checksum in the archive is the word of the file: the same one for other bytes is no proof.
    @Test func theChecksumIsNotBelieved() async throws {
        let old = smallWorkbook(sheet: "<a><b/></a>")
        var new = smallWorkbook(sheet: "<a><c/></a>")
        new[4].crc = UInt32(crc32(old[4].data))
        let error = await reason { _ = try books(old, new).differences() }
        #expect(error == PairWalkError(reason: .unreadable(.crcMismatch), side: .copy))
    }
}

// MARK: - the table of section 4

@Suite struct PairWalkTests {
    /// Row 1: known edits are found, each once, and nothing else.
    @Test func knownEditsAreFoundOnce() async throws {
        let rows = (1...9).map { row($0) }
        var edited = rows
        edited[3] = row(4, "7")
        edited.remove(at: 6)
        let found = try await compare(
            sheet(rows, after: "<mergeCells><mergeCell ref=\"A1:B1\"/><mergeCell ref=\"A2:B2\"/></mergeCells><x/>"),
            sheet(edited, after: "<mergeCells><mergeCell ref=\"A2:B2\"/></mergeCells><x a=\"1\"/>"))
        #expect(
            shown(found) == [
                "\(row(4))→\(row(4, "7"))", "\(row(7))→", "<mergeCell ref=\"A1:B1\"/>→", "<x/>→<x a=\"1\"/>",
            ])
        #expect(found.map { $0.source.first?.row } == [4, 7, nil, nil])
        #expect(
            found.map { $0.source.first?.item } == [
                ElementStep(name: "row", ordinal: 3, position: 3), ElementStep(name: "row", ordinal: 6, position: 6),
                ElementStep(name: "mergeCell", ordinal: 0, position: 0), nil,
            ])
        #expect(found.map { $0.source.first?.section?.name } == ["sheetData", "sheetData", "mergeCells", "x"])
        #expect(found.last?.source.first?.section?.position == 2)
    }

    /// Row 2: one byte anywhere. Either the part is no XML any more, or the difference is found.
    @Test func everyByteCounts() async throws {
        let old = Array(
            ("\u{FEFF}<?xml version=\"1.0\"?>\r\n<!-- a --><worksheet xmlns=\"\(main)\" xmlns:x=\"u\" >\n <x:a b='1'  c=\"2\"/>"
                + "<sheetData> <row r=\"1\"><c><f>A1 &amp; 2</f></c></row> t <!--b--><row r=\"3\"/></sheetData >"
                + "<e><![CDATA[ x ]]><?pi q?></e>\n</worksheet>\n<!-- end -->\n").utf8)
        var (found, unreadable) = (0, 0)
        for index in old.indices {
            var new = old
            new[index] = old[index] == 0x37 ? 0x38 : 0x37  // "7"
            let books = try books([part("a.xml", old)], [part("a.xml", new)])
            #expect(try books.differences().map(\.content) == [.different])
            do {
                let pair = try await PairWalk.compare(PartName(rawValue: "/a.xml"), in: books)
                #expect(!pair.isSame, "byte \(index)")
                _ = try changes(pair, in: books)
                found += 1
            } catch let error as PairWalkError {
                guard case .unreadable = error.reason else { throw error }
                #expect(error.side == .copy)
                unreadable += 1
            }
        }
        #expect(found > 60 && unreadable > 60)
    }

    /// Row 3: one edit in a long sheet is one change, not a shift of all that follows.
    @Test(arguments: [0, 1_499, 2_999])
    func oneEditOfALongSheet(at index: Int) async throws {
        let rows = (1...3_000).map { row($0 * 2) }
        var (changed, removed, inserted) = (rows, rows, rows)
        changed[index] = row(index * 2 + 2, "9")
        removed.remove(at: index)
        inserted.insert(row(index * 2 + 1), at: index)
        #expect(try await compare(sheet(rows), sheet(changed)).count == 1)
        #expect(try await shown(compare(sheet(rows), sheet(removed))) == ["\(rows[index])→"])
        #expect(try await shown(compare(sheet(rows), sheet(inserted))) == ["→\(row(index * 2 + 1))"])
    }

    /// Row 4: every row changed, and some of them gone: rows go by their number, so there is no limit.
    @Test func everyRowChanged() async throws {
        let numbers = Array(1...5_000)
        let found = try await compare(
            sheet(numbers.map { row($0) }), sheet(numbers.filter { $0 % 3 != 0 }.map { row($0, "2") }))
        #expect(found.count == 5_000)
        #expect(found.filter(\.copy.isEmpty).count == 1_666)
        #expect(
            found.allSatisfy { $0.source.count == 1 && ($0.copy.first?.row ?? $0.source[0].row) == $0.source[0].row })
    }

    /// The remark under the table: the bytes before the root, and those after it.
    @Test(arguments: [
        ("<a/>", "\u{FEFF}<a/>", "→\u{FEFF}", PartStretches.Kind.prolog),
        (
            "<?xml version=\"1.0\"?><a/>", "<?xml version=\"1.0\"?>\n<a/>",
            "<?xml version=\"1.0\"?>→<?xml version=\"1.0\"?>\n", .prolog
        ),
        ("<!--1--><a/>", "<!--2--><a/>", "<!--1-->→<!--2-->", .prolog),
        ("<a><b/></a>", "<!--2--><a x=\"\"><b/></a>", "→<!--2-->", .prolog),
        ("<a/>\n", "<a/>", "\n→", .epilogue), ("<a></a>", "<a></a><!--z-->", "→<!--z-->", .epilogue),
    ])
    func bytesOutsideTheRoot(_ old: String, _ new: String, _ first: String, _ kind: PartStretches.Kind) async throws {
        let found = try await compare(old, new)
        #expect(shown(found).first == first)
        #expect((found.first?.source.first ?? found.first?.copy.first)?.kind == kind)
    }
}

// MARK: - what the eye does not see

@Suite struct PairWalkMarkupTests {
    /// None of these changes a value; all of them are bytes of the workbook.
    @Test(arguments: [
        ("<c r=\"A1\" s=\"1\"><v>1</v></c>", "<c s=\"1\" r=\"A1\"><v>1</v></c>"),  // the order of attributes
        ("<c r=\"A1\"><v>1</v></c>", "<c  r=\"A1\"><v>1</v></c>"), ("<c r=\"A1\"/>", "<c r=\"A1\" />"),
        ("<c r=\"A1\"/>", "<c r='A1'/>"), ("<c r=\"A1\"/>", "<c r=\"A1\"></c>"),
        ("<c><v>1</v></c>", "<c>\n<v>1</v></c>"), ("<c><v>1</v></c>", "<c><!-- x --><v>1</v></c>"),
        ("<c><v>1</v></c>", "<c><v>1</v><?p x?></c>"), ("<c><f>1&gt;2</f></c>", "<c><f>1>2</f></c>"),
        ("<c><f>A</f></c>", "<c><f><![CDATA[A]]></f></c>"), ("<c><v>é</v></c>", "<c><v>e\u{301}</v></c>"),
        ("<c a=\"1&#10;2\"/>", "<c a=\"1\n2\"/>"), ("<c xmlns:q=\"u\"/>", "<c xmlns:q=\"w\"/>"),
    ])
    func insideARow(_ old: String, _ new: String) async throws {
        func whole(_ cell: String) -> String { sheet([row(1), "<row r=\"2\">\(cell)</row>", row(3)]) }
        let found = try await compare(whole(old), whole(new))
        #expect(found.count == 1 && found.first?.source.first?.row == 2 && found.first?.copy.first?.row == 2)
    }

    /// Bytes between elements go with the tag after them.
    @Test func betweenRows() async throws {
        let rows = [row(1), row(2), row(3)]
        for bytes in ["\r\n", "<!-- x -->", "<?p?>", "text"] {
            let found = try await compare(sheet(rows), sheet([rows[0], bytes + rows[1], rows[2]]))
            #expect(shown(found) == ["\(rows[1])→\(bytes)\(rows[1])"])
        }
        let found = try await compare(sheet(rows), sheet(rows + [" "]))
        #expect(shown(found) == ["</sheetData>→ </sheetData>"])
        #expect(found.first?.source.first?.section?.name == "sheetData")
    }

    /// A namespace of the root gives every element another meaning. The bytes that say so are found, and every stretch
    /// comes with the tags its prefixes are declared in.
    @Test func namespaces() async throws {
        let old =
            "<x:worksheet xmlns:x=\"\(main)\"><x:sheetData xmlns:y=\"u\"><x:row r=\"1\"/><x:row r=\"2\" y:a=\"1\"/>"
            + "</x:sheetData></x:worksheet>"
        let foreign = try await compare(old, old.replacingOccurrences(of: main, with: "urn:other"))
        #expect(foreign.count == 1 && foreign.first?.source.first?.kind == .root)
        let inner = try await compare(old, old.replacingOccurrences(of: "\"u\"", with: "\"w\""))
        #expect(shown(inner) == ["<x:sheetData xmlns:y=\"u\">→<x:sheetData xmlns:y=\"w\">"])

        let found = try await compare(old, old.replacingOccurrences(of: "y:a=\"1\"", with: "y:a=\"2\""))
        let stretch = try #require(found.first?.copy.first)
        #expect(stretch.row == 2 && stretch.item?.name == "x:row")
        #expect(text(stretch.rootTag) == "<x:worksheet xmlns:x=\"\(main)\">")
        #expect(text(stretch.sectionTag) == "<x:sheetData xmlns:y=\"u\">")
    }

    @Test(arguments: [true, false], ["UTF-16", nil])
    func utf16(bigEndian: Bool, declared: String?) async throws {
        func encoded(_ rows: [String], mark: Bool = true, declared name: String?) -> [UInt8] {
            let head = "<?xml version=\"1.0\"" + (name.map { " encoding=\"\($0)\"" } ?? "") + " standalone='yes'?>"
            let units = Array((head + sheet(rows)).utf16)
            return ((mark ? [0xFEFF] : []) + units).flatMap { unit in
                bigEndian ? [UInt8(unit >> 8), UInt8(unit & 255)] : [UInt8(unit & 255), UInt8(unit >> 8)]
            }
        }
        let rows = [row(1, "é😀"), row(2)]
        let old = encoded(rows, declared: declared)
        #expect(try await compare(old, old).changes.isEmpty)
        let (_, found) = try await compare(old, encoded([rows[0], row(2, "😀")], declared: declared))
        #expect(shown(found) == ["\(row(2))→\(row(2, "😀"))"])

        // the same text in other bytes
        if declared == nil {
            let new = Array(("<?xml version=\"1.0\" standalone='yes'?>" + sheet(rows)).utf8)
            let (pair, changes) = try await compare(old, new)
            #expect(pair.isEncodingChanged && changes.isEmpty)
        } else {
            let (pair, _) = try await compare(old, encoded(rows, declared: bigEndian ? "utf-16BE" : "utf-16LE"))
            #expect(!pair.isEncodingChanged && pair.changes.count == 1)
            // a mark that went away
            let name = bigEndian ? "UTF-16BE" : "UTF-16LE"
            let (bare, changes) = try await compare(
                encoded(rows, declared: name), encoded(rows, mark: false, declared: name))
            #expect(bare.isEncodingChanged && changes.isEmpty)
        }
    }

    @Test func whatCannotBeReadIsRefused() async throws {
        let broken: [[UInt8]] = [
            Array("<a><b></a>".utf8), Array("<!DOCTYPE a><a/>".utf8), Array("x".utf8), [],
            Array("<?xml version=\"1.0\" encoding=\"windows-1251\"?><a/>".utf8), Array("<a/>".utf8) + [0],
            // UTF-16 that says the other order, and one that says UTF-8
            "<?xml version=\"1.0\" encoding=\"UTF-16BE\"?><a/>".utf16.flatMap { [UInt8($0), 0] },
            [0xFF, 0xFE] + "<?xml version=\"1.0\" encoding=\"UTF-8\"?><a/>".utf16.flatMap { [UInt8($0), 0] },
        ]
        for bytes in broken {
            for side in [PairSide.source, .copy] {
                let good = Array("<a/>".utf8)
                let error = await reason {
                    _ = try await compare(side == .source ? bytes : good, side == .source ? good : bytes)
                }
                #expect(error?.side == side, "\(bytes)")
                if case .unreadable? = error?.reason {} else { Issue.record("\(bytes): \(String(describing: error))") }
            }
        }
    }
}

// MARK: - the correspondence

@Suite struct StretchMatchTests {
    private func list(_ items: [String]) -> String { "<a><l>\(items.joined())</l><z/></a>" }
    private func item(_ number: Int) -> String { "<i n=\"\(number)\"/>" }

    @Test func insertionsRemovalsAndMoves() async throws {
        let items = (0..<40).map(item)
        var new = items
        new.insert(item(100), at: 30)
        new.remove(at: 10)
        #expect(try await shown(compare(list(items), list(new))) == ["\(item(10))→", "→\(item(100))"])
        new = items
        new.swapAt(4, 5)
        #expect(try await compare(list(items), list(new)).count == 2)
        // equal elements: one of three is gone
        #expect(try await compare(list([item(1), item(1), item(1)]), list([item(1), item(1)])).count == 1)
    }

    /// One removed and one changed next to each other: which is which cannot be known, and is not guessed.
    @Test func doubtIsOneChange() async throws {
        let items = (0..<6).map(item)
        let found = try await compare(list(items), list([items[0], item(77)] + items[3...]))
        #expect(found.count == 1 && found[0].source.count == 2 && found[0].copy.count == 1)
        // names leave no doubt
        let named = try await compare("<a><b/><c/><d/><e/></a>", "<a><b/><d x=\"\"/><n/><e/></a>")
        #expect(shown(named) == ["<c/>→", "<d/>→<d x=\"\"/>", "→<n/>"])
        let grown = try await compare("<a><b/><c/></a>", "<a><b><i/></b><c/></a>")
        #expect(shown(grown) == ["<b/>→<b>", "→<i/>", "→</b>"])
    }

    /// Of elements that start and end with the same bytes a whole one is named, not the end of one and the start of the
    /// next.
    @Test func aWholeElementIsNamed() async throws {
        func anchors(_ names: String) -> String { "<a>\(names.map { "<x><\($0)/><t/></x>" }.joined())</a>" }
        for (old, new) in [("bcd", "bd"), ("bd", "bcd"), ("bcd", "bc"), ("bcd", "cd"), ("bcdef", "bdf")] {
            let found = try await compare(anchors(old), anchors(new))
            let gone = Set(old).symmetricDifference(new).sorted()
            #expect(
                found.map { text(($0.source + $0.copy).flatMap(\.bytes)) }
                    == gone.flatMap { ["<x>", "<\($0)/>", "<t/>", "</x>"] })
            #expect(found.allSatisfy { ($0.source + $0.copy).count == 1 })
            #expect(Set(found.map { ($0.source + $0.copy).first?.section?.ordinal }).count == gone.count)
        }
    }

    @Test func rowsWithoutOrderOrNumbers() async throws {
        let twice = [row(1), row(2), row(2, "5"), row(1), row(9)]
        var new = twice
        new[2] = row(2, "6")
        #expect(try await shown(compare(sheet(twice), sheet(new))) == ["\(row(2, "5"))→\(row(2, "6"))"])
        #expect(try await compare(sheet(twice), sheet([row(1), row(2), row(2, "5"), row(9)])).count == 1)
        let bare = (0..<3_000).map { "<row><c><v>\($0)</v></c></row>" }
        #expect(
            try await compare(sheet(bare), sheet(bare.map { $0.replacingOccurrences(of: "<v>", with: "<v>0") })).count
                == 3_000)
        #expect(
            try await compare(
                sheet(["<row r=\"x\"/>", "<row r=\"0\"/>"]), sheet(["<row r=\"y\"/>", "<row r=\"0\"/>"])
            ).count == 1)
    }

    @Test func aSheetWithTwoLists() async throws {
        let old = "<w><sheetData>\(row(1))\(row(2))</sheetData><q/><sheetData>\(row(1))</sheetData></w>"
        let new = "<w><sheetData>\(row(1))\(row(2))</sheetData><q/></w>"
        let found = try await compare(old, new)
        #expect(found.flatMap(\.source).map { text($0.bytes) } == ["<sheetData>", row(1), "</sheetData>"])
        #expect(found.first?.source.first?.section == ElementStep(name: "sheetData", ordinal: 1, position: 2))
    }

    @Test func pastTheLimitIsARefusal() async throws {
        var limits = PairWalk.Limits()
        limits.changes = 10
        let items = (0..<100).map(item)
        // six out, five in
        let new = items.enumerated().compactMap { $0 % 10 == 0 && $0 < 60 ? nil : $1 } + (200..<205).map(item)
        let error = await reason { _ = try await compare(list(items), list(new), limits) }
        #expect(error == PairWalkError(reason: .tooManyChanges, side: nil))
        #expect(try await compare(list(items), list(Array(new.dropLast())), limits).count == 10)
        // all replaced by the same elements in the same places: there is no doubt
        #expect(try await compare(list(items), list((300..<400).map(item)), limits).count == 100)
        // and all gone
        #expect(try await compare(list(items), list([]), limits).count == 100)
    }

    @Test func limitsOfSize() async throws {
        var limits = PairWalk.Limits()
        limits.stretches = 5
        #expect(try await compare("<a><b/><c/></a>", "<a><b/><c x=\"\"/></a>", limits).count == 1)
        var error = await reason { _ = try await compare("<a><b/><c/></a>", "<a><b/><c/><d/><e/></a>", limits) }
        #expect(error == PairWalkError(reason: .tooLong, side: .copy))
        limits = PairWalk.Limits()
        limits.bytes = 100
        let long = "<a><b>\(String(repeating: "x", count: 1 << 20))</b></a>"
        error = await reason { _ = try await compare(long, "<a/>", limits) }
        #expect(error == PairWalkError(reason: .tooLong, side: .source))
    }

    @Test func aCancelledTaskGivesNoAnswer() async throws {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await reason { _ = try await compare("<a/>", "<b/>") }
        }
        #expect(await task.value?.reason == .cancelled)
    }

    /// Parts of any shape, much alike and much changed: `compare` rebuilds the copy from the changes every time.
    @Test func nothingIsLostInAnyShape() async throws {
        var random = SystemRandomNumberGenerator()
        func part() -> [[String]] {
            (0..<Int.random(in: 0...6, using: &random)).map { _ in
                let children = (0..<Int.random(in: 0...5, using: &random)).map { _ in
                    ["<b/>", "<c/>", "<c>1</c>", " <b/>", "<row r=\"1\"/>", "<row r=\"2\"/>", "<row r=\"x\"/>"]
                        .randomElement(using: &random) ?? ""
                }
                let name = ["x", "y", "sheetData"].randomElement(using: &random) ?? "x"
                return children.isEmpty && Bool.random(using: &random)
                    ? ["<\(name)/>"] : ["<\(name)>"] + children + ["</\(name)>"]
            }
        }
        func text(_ part: [[String]]) -> String { "<a>\(part.joined().joined())</a>" }
        for _ in 0..<600 {
            let old = part()
            var new = Bool.random(using: &random) ? part() : old
            for _ in 0..<Int.random(in: 0...3, using: &random) where !new.isEmpty {
                let index = Int.random(in: new.indices, using: &random)
                switch Int.random(in: 0...3, using: &random) {
                case 0: new.remove(at: index)
                case 1: new.insert(new[index], at: Int.random(in: new.indices, using: &random))
                case 2 where new[index].count > 2: new[index].remove(at: 1)
                default: if new[index].count > 1 { new[index].insert("<c/>", at: 1) }
                }
            }
            _ = try await compare(text(old), text(new))
        }
    }

    /// Lists of random edits against the slow definition of the same thing: the longest common subsequence.
    @Test func fewestInsertionsAndRemovals() async throws {
        var random = SystemRandomNumberGenerator()
        for _ in 0..<150 {
            let old = (0..<Int.random(in: 0...12, using: &random)).map { _ in Int.random(in: 0...3, using: &random) }
            let new = (0..<Int.random(in: 0...12, using: &random)).map { _ in Int.random(in: 0...3, using: &random) }
            let found = try await compare(list(old.map(item)), list(new.map(item)))
            var common = [[Int]](repeating: [Int](repeating: 0, count: new.count + 1), count: old.count + 1)
            for i in old.indices {
                for j in new.indices {
                    common[i + 1][j + 1] = old[i] == new[j] ? common[i][j] + 1 : max(common[i][j + 1], common[i + 1][j])
                }
            }
            let fewest = old.count + new.count - 2 * common[old.count][new.count]
            // `<l>` and `<l></l>` never change here
            #expect(found.reduce(0) { $0 + $1.source.count + $1.copy.count } == fewest, "\(old) \(new)")
        }
    }
}

// MARK: - books on disk

private let environment = ProcessInfo.processInfo.environment
private let runs = environment["XLOPT_REPAIR_RUNS"]
private let corpora = ["XLOPT_CORPUS_PRIVATE", "XLOPT_CORPUS_PUBLIC"].compactMap { environment[$0] }

private func open(_ url: URL) throws -> ZipPackage {
    let file = try ReadOnlyFile(url: url)
    let limits = ReadLimits()
    return ZipPackage(
        file: file, index: try ZipArchiveReader.read(file, limits: limits), limits: limits,
        budget: DecompressionBudget(limit: limits.maxTotalUncompressedBytes))
}

private func peakMemory() -> Int {
    #if canImport(Darwin)
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Int(usage.ru_maxrss) / 1_048_576
    #else
        return 0
    #endif
}

/// Not in CI. Only numbers and the names of our own files are printed.
@Suite(.serialized) struct PairWalkCorpusTests {
    /// Every pair of a broken book and the repaired one, `NN-before` or `NN-00` and `NN-x`, in the folders of
    /// `XLOPT_REPAIR_RUNS`, separated by ":".
    @Test(.enabled(if: runs != nil)) func repairedBooks() async throws {
        var (pairs, parts, total, groups, refused) = (0, 0, 0, 0, 0)
        for folder in (runs ?? "").split(separator: ":") {
            let files = try FileManager.default.contentsOfDirectory(
                at: URL(filePath: String(folder)), includingPropertiesForKeys: nil
            ).filter { $0.pathExtension.hasPrefix("xls") }.sorted { $0.path < $1.path }
            let sources = files.filter {
                $0.lastPathComponent.contains("-before.") || $0.lastPathComponent.contains("-00.")
            }
            for source in sources {
                let number = source.lastPathComponent.prefix { $0 != "-" } + "-"
                for copy in files where copy.lastPathComponent.hasPrefix(number) && copy != source {
                    let books = try PairedBooks(
                        source: try open(source), copy: try ReadOnlyFile(url: copy), limits: ReadLimits())
                    var line = "\(source.lastPathComponent) \(copy.lastPathComponent):"
                    for entry in try books.differences() {
                        parts += 1
                        guard entry.content == .different, let part = entry.part else {
                            line += " \(entry.sourceName ?? entry.copyName ?? "") \(entry.content);"
                            continue
                        }
                        do {
                            let pair = try await PairWalk.compare(part, in: books)
                            #expect(!pair.isSame)
                            let found = try changes(pair, in: books)
                            total += found.count
                            groups += found.count { $0.source.count > 1 || $0.copy.count > 1 }
                            line += " \(part.rawValue) \(found.count);"
                        } catch let error as PairWalkError {
                            refused += 1
                            line += " \(part.rawValue) \(error);"
                        }
                    }
                    pairs += 1
                    print(line)
                }
            }
        }
        print("pairs \(pairs), entries \(parts), changes \(total), of them in doubt \(groups), refused \(refused)")
        #expect(pairs > 0 && refused == 0)
    }

    /// Every part of every book with itself: read as XML by both sides, the stretches cover it all and are the same.
    @Test(.enabled(if: !corpora.isEmpty)) func sameBooks() async throws {
        var (count, parts, notXML, refusals) = (0, 0, 0, [String: Int]())
        for corpus in corpora {
            let all = FileManager.default.enumerator(at: URL(filePath: corpus), includingPropertiesForKeys: nil)
            for url in all?.allObjects as? [URL] ?? [] where url.pathExtension.lowercased().hasPrefix("xl") {
                guard let source = try? open(url) else { continue }
                let books = try PairedBooks(source: source, copy: source.file, limits: ReadLimits())
                #expect(try books.differences().isEmpty)
                count += 1
                for part in source.index.parts {
                    let head = (try? source.prefix(part, upTo: 1 << 20)).flatMap { stream -> [UInt8]? in
                        var buffer = [UInt8](repeating: 0, count: 64)
                        guard let count = try? stream.fill(&buffer) else { return nil }
                        return Array(buffer[..<count])
                    }
                    guard let head, head.contains(0x3C) else {
                        notXML += 1
                        continue
                    }
                    do {
                        let pair = try await PairWalk.compare(part, in: books)
                        #expect(pair.isSame)
                        let size = try wholeSize(part, source)
                        #expect(pair.source.encoding != .utf8 || pair.source.stretches.last?.end == size)
                        parts += 1
                    } catch let error as PairWalkError {
                        refusals["\(error.reason)".prefix(40).description, default: 0] += 1
                    }
                }
            }
        }
        print("books \(count), parts \(parts), not XML \(notXML), refused \(refusals)")
        #expect(count > 0 && parts > 0)
    }

    private func wholeSize(_ part: PartName, _ package: ZipPackage) throws -> Int64? {
        package.index.entry(for: part)?.uncompressedSize
    }

    /// `XLOPT_BIG_PAIR`: two files, separated by ":".
    @Test(.enabled(if: environment["XLOPT_BIG_PAIR"] != nil)) func bigPair() async throws {
        let paths = (environment["XLOPT_BIG_PAIR"] ?? "").split(separator: ":").map(String.init)
        let before = peakMemory()
        let clock = ContinuousClock()
        let start = clock.now
        let books = try PairedBooks(
            source: try open(URL(filePath: paths[0])), copy: try ReadOnlyFile(url: URL(filePath: paths[1])),
            limits: ReadLimits())
        let entries = try books.differences()
        let listed = clock.now
        print("entries \(entries.count) \(listed - start), peak \(before) → \(peakMemory()) MB")
        for entry in entries {
            guard entry.content == .different, let part = entry.part else { continue }
            let first = clock.now
            let pair = try await PairWalk.compare(part, in: books)
            let second = clock.now
            var (bytes, count) = (0, 0)
            try pair.forEachChange(in: books) { change in
                count += 1
                bytes += change.source.reduce(0) { $0 + $1.bytes.count } + change.copy.reduce(0) { $0 + $1.bytes.count }
            }
            #expect(count == pair.changes.count)
            print(
                "\(part.rawValue): stretches \(pair.source.stretches.count), changes \(count), \(bytes) bytes;",
                "compare \(second - first), bytes \(clock.now - second), peak \(peakMemory()) MB")
        }
    }
}
