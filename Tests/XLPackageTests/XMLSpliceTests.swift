import Foundation
import Testing

@testable import XLPackage

// MARK: - helpers

/// Hands out the bytes in pieces of the given sizes, cycling; a size 0 piece is skipped.
private final class ChunkedSource: ByteSource {
    private let bytes: [UInt8]
    private let sizes: [Int]
    private var produced = 0
    private var turn = 0

    init(_ bytes: [UInt8], sizes: [Int]) {
        self.bytes = bytes
        self.sizes = sizes.filter { $0 > 0 }
    }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws(PartReadError) -> Int {
        let size = sizes.isEmpty ? buffer.count : sizes[turn % sizes.count]
        turn += 1
        let count = min(buffer.count, size, bytes.count - produced)
        guard count > 0 else { return 0 }
        buffer.copyBytes(from: bytes[produced..<produced + count])
        produced += count
        return count
    }
}

private let relationshipsNamespace = "http://schemas.openxmlformats.org/package/2006/relationships"
private let contentTypesNamespace = "http://schemas.openxmlformats.org/package/2006/content-types"
private let mainNamespace = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
private let strictMainNamespace = "http://purl.oclc.org/ooxml/spreadsheetml/main"
private let officeRelationships = "http://schemas.openxmlformats.org/officeDocument/2006/relationships"
private let strictOfficeRelationships = "http://purl.oclc.org/ooxml/officeDocument/relationships"
private let relationshipID = XMLName(.officeRelationships, "id")

private func dropRelationship(_ id: String, expected: Int = 1) -> SpliceEdit {
    SpliceEdit(selector: .relationship(id: id), removal: .element, expectedMatches: expected)
}

private func dropOverride(_ part: String, expected: Int = 1) -> SpliceEdit {
    SpliceEdit(
        selector: .contentTypeOverride(part: PartName(rawValue: part)), removal: .element, expectedMatches: expected)
}

private func cutPageSetup(_ ids: [String], expected: Int = 1) -> SpliceEdit {
    SpliceEdit(
        selector: .pageSetup(relationshipIds: ids), removal: .attribute(relationshipID), expectedMatches: expected)
}

/// Both passes over the same bytes; the result as one array.
private func splice(
    _ bytes: [UInt8], _ edits: [SpliceEdit], sizes: [Int] = [], limits: ReadLimits = ReadLimits(),
    outputChunk: Int = 64 << 10
) throws(SpliceError) -> [UInt8] {
    let ranges = try XMLSplice.locate(edits, in: ChunkedSource(bytes, sizes: sizes), limits: limits)
    var output: [UInt8] = []
    do throws(SpliceApplyError<Never>) {
        try XMLSplice.apply(ranges, from: ChunkedSource(bytes, sizes: sizes), chunkBytes: outputChunk) { chunk in
            output.append(contentsOf: chunk)
        }
    } catch {
        switch error {
        case .splice(let failure): throw failure
        }
    }
    return output
}

private func splice(_ text: String, _ edits: [SpliceEdit], sizes: [Int] = []) throws(SpliceError) -> String {
    String(decoding: try splice(Array(text.utf8), edits, sizes: sizes), as: UTF8.self)
}

private func spliceError(_ bytes: [UInt8], _ edits: [SpliceEdit]) -> SpliceError? {
    do {
        _ = try splice(bytes, edits)
        return nil
    } catch {
        return error
    }
}

private func spliceError(_ text: String, _ edits: [SpliceEdit]) -> SpliceError? {
    spliceError(Array(text.utf8), edits)
}

private func rels(_ body: String, prefix: String = "") -> String {
    let declaration =
        prefix.isEmpty ? "xmlns=\"\(relationshipsNamespace)\"" : "xmlns:\(prefix)=\"\(relationshipsNamespace)\""
    let name = prefix.isEmpty ? "Relationships" : "\(prefix):Relationships"
    return "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<\(name) \(declaration)>\(body)</\(name)>"
}

private func sheet(_ body: String, main: String = mainNamespace, relationships: String = officeRelationships) -> String
{
    "<worksheet xmlns=\"\(main)\" xmlns:r=\"\(relationships)\"><sheetData/>\(body)</worksheet>"
}

/// The reference prototype (`Tools/fixtures/pkg_reference.py`): its plan of edits for a fixture, each edited
/// part's bytes before and after its own regex splice.
private struct ReferencePart: Decodable {
    let fixture: String
    let part: String
    let kind: String  // relationship | override | pageSetup
    let values: [String]
    let matches: Int
    let source: String  // base64
    let result: String  // base64
}

private enum Reference {
    static let repository = URL(filePath: #filePath)
        .deletingLastPathComponent()  // XLPackageTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()

    static let script = """
        import base64, json, re, sys
        sys.path.insert(0, sys.argv[1])
        import pkg_reference as r
        out = []
        for path in sys.argv[2:]:
            try:
                p = r.plan(path)
                pkg = r.Package(path)
            except Exception:
                continue
            edits = p.get("edits") or {}
            def add(part, kind, values, matches, source, result):
                out.append({"fixture": path, "part": part, "kind": kind, "values": sorted(values), "matches": matches,
                            "source": base64.b64encode(source).decode(), "result": base64.b64encode(result).decode()})
            for part, ids in (edits.get("relationships") or {}).items():
                data = pkg.read(part, r.MAX_META_PART)
                add(part, "relationship", ids, len(ids), data, r.splice_out(data, "Relationship", "Id", set(ids)))
            for part, ids in (edits.get("pageSetup") or {}).items():
                data = pkg.read(part)
                prefixes = r.rel_prefixes(data)
                count = 0
                for tag in r.PAGE_SETUP_TAG.finditer(data):
                    for a in re.finditer(rb"\\s+([\\w.-]+):id\\s*=\\s*([\\"'])(.*?)\\2", tag.group(0), re.S):
                        if a.group(1) in prefixes and a.group(3).decode() in ids:
                            count += 1
                add(part, "pageSetup", ids, count, data, r.cut_page_setup_rid(data, set(ids)))
            overrides = edits.get("overrides") or []
            if overrides:
                data = pkg.read("[Content_Types].xml", r.MAX_META_PART)
                add("[Content_Types].xml", "override", overrides, len(overrides), data,
                    r.splice_out(data, "Override", "PartName", set(overrides)))
        json.dump(out, sys.stdout)
        """

    /// nil when Python cannot run here.
    static let parts: [ReferencePart]? = {
        let fixtures = ["PKG-003", "META-001"].flatMap { folder in
            (try? FileManager.default.contentsOfDirectory(
                at: repository.appending(path: "Tests/Fixtures/\(folder)"), includingPropertiesForKeys: nil)) ?? []
        }
        .filter { ["xlsx", "xlsm"].contains($0.pathExtension) }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments =
            ["python3", "-I", "-c", script, repository.appending(path: "Tools/fixtures").path] + fixtures.map(\.path)
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = try output.fileHandleForReading.readToEnd() ?? Data()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            return try JSONDecoder().decode([ReferencePart].self, from: data)
        } catch {
            return nil
        }
    }()

    static func edits(_ part: ReferencePart) -> [SpliceEdit] {
        switch part.kind {
        case "relationship": part.values.map { dropRelationship($0) }
        case "override": part.values.map { dropOverride("/" + $0) }
        default: [cutPageSetup(part.values, expected: part.matches)]
        }
    }

    static func bytes(_ base64: String) -> [UInt8] {
        Array(Data(base64Encoded: base64) ?? Data())
    }
}

/// A seeded generator: the same mutations on every run and platform.
private struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Counts start elements and matches of one selector, through the ordinary reader.
private final class ElementCounter: XMLEventHandler {
    var elements = 0
    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        elements += 1
        return .proceed
    }
}

private func elementCount(_ bytes: [UInt8]) throws -> Int {
    let counter = ElementCounter()
    _ = try XMLReader(vocabulary: XMLVocabulary([]), limits: ReadLimits()).parse(
        MemoryByteSource(bytes), handler: counter)
    return counter.elements
}

// MARK: - tests

@Suite struct XMLSpliceTests {
    // MARK: the reference prototype

    @Test(.enabled(if: Reference.parts != nil, "python3 is not available"))
    func everyFixtureEditMatchesTheReferenceByteForByte() throws {
        let parts = try #require(Reference.parts)
        // both layout fixtures are among them
        #expect(parts.contains { $0.fixture.hasSuffix("pos_calcchain_rels_layout.xlsx") && $0.kind == "relationship" })
        #expect(parts.contains { $0.fixture.hasSuffix("pos_printer_settings_layout.xlsx") && $0.kind == "pageSetup" })
        #expect(parts.count >= 20)
        for part in parts {
            let result = try splice(Reference.bytes(part.source), Reference.edits(part))
            #expect(
                result == Reference.bytes(part.result),
                "\(URL(filePath: part.fixture).lastPathComponent) \(part.part)")
        }
    }

    @Test(.enabled(if: Reference.parts != nil, "python3 is not available"))
    func chunkBoundaryAtEveryByteOfTheLayoutFixtures() throws {
        let parts = try #require(Reference.parts).filter { $0.fixture.contains("_layout.") }
        #expect(parts.count >= 4)
        var small = ReadLimits()
        small.xmlChunkBytes = 5
        for part in parts {
            let source = Reference.bytes(part.source)
            let expected = Reference.bytes(part.result)
            let edits = Reference.edits(part)
            for cut in 1..<source.count {
                #expect(try splice(source, edits, sizes: [cut, source.count]) == expected, "cut \(cut) \(part.part)")
            }
            #expect(try splice(source, edits, sizes: [1]) == expected)
            #expect(try splice(source, edits, sizes: [3, 1, 7], outputChunk: 1) == expected)
            #expect(try splice(source, edits, sizes: [2], limits: small) == expected)
        }
    }

    // MARK: layouts

    @Test func emptyElementWithEndTagIsRemovedWhole() throws {
        let text = rels(
            "\n  <Relationship Id='rId1' Target='a'/>\n  <Relationship Target=\"b\" Id=\"rId2\" ></Relationship >\n")
        #expect(try splice(text, [dropRelationship("rId2")]) == rels("\n  <Relationship Id='rId1' Target='a'/>\n  \n"))
    }

    @Test func elementWithContentIsRemovedWhole() throws {
        let text = rels(
            "<Relationship Id=\"rId1\"><x:extra xmlns:x=\"urn:x\"><x:y/></x:extra></Relationship><Relationship Id=\"rId2\"/>"
        )
        #expect(try splice(text, [dropRelationship("rId1")]) == rels("<Relationship Id=\"rId2\"/>"))
    }

    @Test func prefixedPackageNamespace() throws {
        let text = rels(
            "<rel:Relationship Id=\"rId1\"/><rel:Relationship Id=\"rId2\"></rel:Relationship>", prefix: "rel")
        #expect(try splice(text, [dropRelationship("rId2")]) == rels("<rel:Relationship Id=\"rId1\"/>", prefix: "rel"))
    }

    @Test func sameLocalNameInAnotherNamespaceStays() throws {
        let other = "<x:Relationship xmlns:x=\"urn:other\" Id=\"rId1\"/>"
        let text = rels(other + "<Relationship Id=\"rId1\"/>")
        #expect(try splice(text, [dropRelationship("rId1")]) == rels(other))
    }

    @Test func whiteSpaceAroundEqualsAndBetweenAttributes() throws {
        let text = sheet("<pageSetup\r\n\tpaperSize = \"9\"\r\n   r:id\t=\r\n'rId1'\torientation='portrait'/>")
        #expect(
            try splice(text, [cutPageSetup(["rId1"])])
                == sheet("<pageSetup\r\n\tpaperSize = \"9\"\torientation='portrait'/>"))
    }

    @Test func attributeIsTheLastOne() throws {
        let text = sheet("<pageSetup orientation=\"landscape\" r:id=\"rId7\" />")
        #expect(try splice(text, [cutPageSetup(["rId7"])]) == sheet("<pageSetup orientation=\"landscape\" />"))
    }

    @Test func strictPageSetup() throws {
        let text = sheet(
            "<pageSetup r:id=\"rId1\"/>", main: strictMainNamespace, relationships: strictOfficeRelationships)
        let expected = sheet("<pageSetup/>", main: strictMainNamespace, relationships: strictOfficeRelationships)
        #expect(try splice(text, [cutPageSetup(["rId1"])]) == expected)
    }

    @Test func pageSetupIdInAnotherNamespaceIsNoMatch() {
        let text = sheet("<pageSetup xmlns:x=\"urn:x\" x:id=\"rId1\"/>")
        #expect(spliceError(text, [cutPageSetup(["rId1"])]) == .matchCount(edit: 0, expected: 1, found: 0))
    }

    @Test func twoPrefixedIdsWithTheSameValueAreAmbiguous() {
        let text = sheet("<pageSetup xmlns:x=\"urn:x\" x:id=\"rId1\" r:id=\"rId1\"/>")
        #expect(spliceError(text, [cutPageSetup(["rId1"])]) == .desync)
    }

    @Test func prefixedIdWithAnotherValueIsTold() throws {
        let text = sheet("<pageSetup xmlns:x=\"urn:x\" x:id=\"rId2\" r:id=\"rId1\"/>")
        #expect(try splice(text, [cutPageSetup(["rId1"])]) == sheet("<pageSetup xmlns:x=\"urn:x\" x:id=\"rId2\"/>"))
    }

    @Test func overrideMatchesWithoutCase() throws {
        let types = { (body: String) in "<Types xmlns=\"\(contentTypesNamespace)\">\(body)</Types>" }
        let text = types(
            "<Default Extension=\"xml\" ContentType=\"a\"/><Override PartName=\"/XL/CalcChain.XML\" ContentType=\"b\"/>"
        )
        let result = try splice(text, [dropOverride("/xl/calcChain.xml")])
        #expect(result == types("<Default Extension=\"xml\" ContentType=\"a\"/>"))
    }

    @Test func mergedEditsAreCutInOnePass() throws {
        let text = rels("<Relationship Id=\"a\"/><Relationship Id=\"b\"/><Relationship Id=\"c\"/>")
        #expect(try splice(text, [dropRelationship("c"), dropRelationship("a")]) == rels("<Relationship Id=\"b\"/>"))
    }

    @Test func byteOrderMarkIsKeptAndCounted() throws {
        let bom: [UInt8] = [0xEF, 0xBB, 0xBF]
        let body = rels("<Relationship Id=\"a\"/><Relationship Id=\"b\"/>")
        let result = try splice(bom + Array(body.utf8), [dropRelationship("a")])
        #expect(result == bom + Array(rels("<Relationship Id=\"b\"/>").utf8))
    }

    @Test func noEditsTouchNothing() throws {
        #expect(try XMLSplice.locate([], in: MemoryByteSource([]), limits: ReadLimits()).isEmpty)
    }

    // MARK: hostile content

    @Test func markupInsideCommentsCDATAAndInstructionsIsNotATag() throws {
        let decoy = "<Relationship Id=\"rId1\"/>"
        let noise =
            "<!-- \(decoy) > - not -> here- --><?pi \(decoy) ?? > ?><x:t xmlns:x=\"urn:x\"><![CDATA[\(decoy) ]] ]> ]]></x:t>"
        let text = rels(noise + "<Relationship Id=\"rId1\" Target=\"a>b\" x=' \"q\" &apos;&lt;'/>" + noise)
        #expect(try splice(text, [dropRelationship("rId1")]) == rels(noise + noise))
    }

    @Test func valuesWithReferences() throws {
        let text = rels("<Relationship Id=\"a&amp;b&#60;&#x3E;&quot;\"/><Relationship Id=\"c\"/>")
        #expect(try splice(text, [dropRelationship("a&b<>\"")]) == rels("<Relationship Id=\"c\"/>"))
    }

    @Test func valuesWithWhiteSpaceCompareAsSAX2SeesThem() throws {
        // libxml2 turns each white-space character of an attribute value into a space
        let text = rels("<Relationship Id=\"a\tb\nc\"/><Relationship Id=\"d\"/>")
        #expect(try splice(text, [dropRelationship("a b c")]) == rels("<Relationship Id=\"d\"/>"))
    }

    @Test func utf16AndOtherEncodingsAreRefused() {
        let text = rels("<Relationship Id=\"a\"/>")
        let little: [UInt8] = [0xFF, 0xFE] + text.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
        let big: [UInt8] = [0xFE, 0xFF] + text.utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }
        let bare: [UInt8] = text.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
        for bytes in [little, big, bare] {
            #expect(spliceError(bytes, [dropRelationship("a")]) == .unsupportedEncoding)
        }
        let latin = text.replacing("UTF-8", with: "ISO-8859-1")
        #expect(spliceError(latin, [dropRelationship("a")]) == .unsupportedEncoding)
        // a value outside ASCII: libxml2 hands out UTF-8, the lexer sees one Latin-1 byte; the cause is named
        let accented = Array(latin.replacing("Id=\"a\"", with: "Id=\"a\u{E9}\"").unicodeScalars.map { UInt8($0.value) })
        #expect(spliceError(accented, [dropRelationship("a\u{E9}")]) == .unsupportedEncoding)
    }

    @Test func truncatedPartIsAReadError() {
        let text = Array(rels("<Relationship Id=\"a\"/><Relationship Id=\"b\"/>").utf8)
        for length in [1, 10, text.count / 2, text.count - 1] {
            guard case .read = spliceError(Array(text[..<length]), [dropRelationship("a")]) else {
                Issue.record("length \(length)")
                continue
            }
        }
    }

    @Test func doctypeIsRefusedByTheReader() {
        let text = "<!DOCTYPE r [<!ENTITY e \"x\">]>" + rels("<Relationship Id=\"a\"/>").split(separator: "\n")[1]
        #expect(spliceError(String(text), [dropRelationship("a")]) == .read(.dtdForbidden))
    }

    @Test func matchCountIsExact() {
        let text = rels("<Relationship Id=\"a\"/><Relationship Id=\"a\"/>")
        #expect(spliceError(text, [dropRelationship("a")]) == .matchCount(edit: 0, expected: 1, found: 2))
        #expect(spliceError(text, [dropRelationship("b")]) == .matchCount(edit: 0, expected: 1, found: 0))
        #expect(spliceError(text, [dropRelationship("a", expected: 3)]) == .matchCount(edit: 0, expected: 3, found: 2))
    }

    @Test func overlappingCutsAreRefused() {
        let text = sheet("<pageSetup r:id=\"rId1\"/>")
        let element = SpliceEdit(selector: .pageSetup(relationshipIds: ["rId1"]), removal: .element, expectedMatches: 1)
        #expect(spliceError(text, [element, cutPageSetup(["rId1"])]) == .overlap)
        #expect(spliceError(text, [cutPageSetup(["rId1"]), cutPageSetup(["rId1"])]) == .overlap)
    }

    @Test func rootIsNeverRemoved() {
        let text = "<Relationship xmlns=\"\(relationshipsNamespace)\" Id=\"a\"/>"
        #expect(spliceError(text, [dropRelationship("a")]) == .overlap)
    }

    // MARK: many selectors

    private func overrides(_ count: Int) -> String {
        "<Types xmlns=\"\(contentTypesNamespace)\">"
            + (0..<count).map { "<Override PartName=\"/xl/Links/link\($0).xml\" ContentType=\"t\"/>" }.joined()
            + "</Types>"
    }

    /// A hostile book: every selector was once compared with every `Override`, 10 billion times here.
    /// Ten times the work may take ten times the time, not a hundred. The time is that of this thread, so other work
    /// on the machine does not count.
    @Test func aHundredThousandOverridesTakeLinearTime() throws {
        func seconds() -> Double {
            var time = timespec()
            clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
            return Double(time.tv_sec) + Double(time.tv_nsec) / 1e9
        }
        func cost(_ count: Int) throws -> Double {
            let bytes = Array(overrides(count).utf8)
            let edits = (0..<count).reversed().map { dropOverride("/XL/links/LINK\($0).xml") }
            let start = seconds()
            let result = try splice(bytes, edits)
            let end = seconds()
            #expect(String(decoding: result, as: UTF8.self) == overrides(0))
            return end - start
        }
        #expect(try cost(100_000) < 50 * cost(10_000))
    }

    @Test func aHundredThousandRelationshipsTakeLinearTime() throws {
        let count = 100_000
        let text = rels((0..<count).map { "<Relationship Id=\"rId\($0)\"/>" }.joined())
        let edits = (0..<count).filter { $0 % 2 == 1 }.map { dropRelationship("rId\($0)") }
        let start = ContinuousClock.now
        let result = try splice(Array(text.utf8), edits)
        #expect(ContinuousClock.now - start < timeLimit(20))
        let kept = rels((0..<count).filter { $0 % 2 == 0 }.map { "<Relationship Id=\"rId\($0)\"/>" }.joined())
        #expect(String(decoding: result, as: UTF8.self) == kept)
    }

    /// Two spellings that Swift calls the same string are two ids in the file.
    @Test func idsCompareByBytes() throws {
        let text = rels("<Relationship Id=\"\u{E9}\"/><Relationship Id=\"e\u{301}\"/>")
        #expect(try splice(text, [dropRelationship("e\u{301}")]) == rels("<Relationship Id=\"\u{E9}\"/>"))
        #expect(try splice(text, [dropRelationship("\u{E9}"), dropRelationship("e\u{301}")]) == rels(""))
        // the case of an id counts, that of a part name does not
        #expect(spliceError(rels("<Relationship Id=\"RID1\"/>"), [dropRelationship("rId1")]) != nil)
    }

    /// Equal selectors count each for itself, and the first one that is over its number is named.
    @Test func equalSelectorsAreCountedApart() {
        let text = rels("<Relationship Id=\"a\"/><Relationship Id=\"b\"/><Relationship Id=\"a\"/>")
        #expect(
            spliceError(text, [dropRelationship("a", expected: 2), dropRelationship("b"), dropRelationship("a")])
                == .matchCount(edit: 2, expected: 1, found: 2))
        #expect(spliceError(text, [dropRelationship("b"), dropRelationship("b")]) == .overlap)
        #expect(throws: Never.self) {
            try splice(sheet("<pageSetup r:id=\"rId1\"/>"), [cutPageSetup(["rId1", "rId2", "rId1"])])
        }
    }

    // MARK: a broken lexer

    @Test func tamperedLexerIsCaughtBySAX2() throws {
        let text = Array(rels("<Relationship Id=\"a\"/><Relationship Id=\"b\"/><Relationship Id=\"c\"/>").utf8)
        let tampers: [(inout [XMLTagLexer.Tag], inout [Int: XMLTagLexer.Detail]) -> Void] = [
            { tags, _ in if tags.count > 1 { tags.remove(at: 1) } },  // a tag lost
            { tags, _ in if let last = tags.last { tags.append(last) } },  // a tag twice
            { tags, _ in  // a wrong depth
                if let index = tags.indices.last {
                    tags[index] = XMLTagLexer.Tag(
                        ordinal: tags[index].ordinal, depth: 5, interest: tags[index].interest)
                }
            },
            { tags, details in  // a tag the lexer did not keep
                for index in tags.indices where tags[index].interest != nil { details[tags[index].ordinal] = nil }
            },
            { _, details in  // another value
                for (key, detail) in details {
                    var changed = detail
                    for index in changed.attributes.indices { changed.attributes[index].rawValue = Array("z".utf8) }
                    details[key] = changed
                }
            },
        ]
        for (number, tamper) in tampers.enumerated() {
            do {
                _ = try XMLSplice.locate(
                    [dropRelationship("b")], in: MemoryByteSource(text), limits: ReadLimits(), tamper: tamper)
                Issue.record("tamper \(number) passed")
            } catch {
                #expect(error == .desync, "tamper \(number)")
            }
        }
    }

    @Test func shiftedOffsetsAreCaughtWhileCopying() throws {
        let text = Array(sheet("<pageSetup orientation=\"landscape\" r:id=\"rId1\"/>").utf8)
        let elements = Array(rels("<Relationship Id=\"a\"/><Relationship Id=\"b\"/>").utf8)
        let cases: [([UInt8], SpliceEdit, Int64)] = [
            (text, cutPageSetup(["rId1"]), 1), (text, cutPageSetup(["rId1"]), -1),
            (elements, dropRelationship("b"), 1), (elements, dropRelationship("b"), -1),
        ]
        for (bytes, edit, shift) in cases {
            let ranges = try XMLSplice.locate(
                [edit], in: MemoryByteSource(bytes), limits: ReadLimits(),
                tamper: { _, details in
                    for (key, detail) in details {
                        var moved = detail
                        moved.start += shift
                        moved.end = moved.end.map { $0 + shift }
                        for index in moved.attributes.indices {
                            moved.attributes[index].start += shift
                            moved.attributes[index].end += shift
                        }
                        details[key] = moved
                    }
                })
            do throws(SpliceApplyError<Never>) {
                try XMLSplice.apply(ranges, from: MemoryByteSource(bytes)) { _ in }
                Issue.record("shift \(shift) passed")
            } catch {
                guard case .splice(.desync) = error else {
                    Issue.record("shift \(shift): \(error)")
                    continue
                }
            }
        }
    }

    @Test func splicedSourceRefusesRangesThatAreNotFromLocate() {
        let bytes = Array("<a><b/></a>".utf8)
        let cases: [[SpliceRange]] = [
            [SpliceRange(offset: 3, length: 4, kind: .element), SpliceRange(offset: 5, length: 2, kind: .element)],
            [SpliceRange(offset: 3, length: 0, kind: .element)],
            [SpliceRange(offset: 20, length: 2, kind: .element)],  // past the end
        ]
        for ranges in cases {
            let source = SplicedSource(MemoryByteSource(bytes), ranges: ranges)
            var buffer = [UInt8](repeating: 0, count: 64)
            var failed = false
            while !failed {
                do {
                    let count = try buffer.withUnsafeMutableBytes { try source.read(into: $0) }
                    if count == 0 { break }
                } catch {
                    failed = true
                }
            }
            #expect(failed && source.spliceFailure != nil)
        }
        let good = SplicedSource(MemoryByteSource(bytes), ranges: [SpliceRange(offset: 3, length: 4, kind: .element)])
        var buffer = [UInt8](repeating: 0, count: 2)
        var output: [UInt8] = []
        while let count = try? buffer.withUnsafeMutableBytes({ try good.read(into: $0) }), count > 0 {
            output += buffer[..<count]
        }
        #expect(output == Array("<a></a>".utf8))
    }

    // MARK: random mutations

    /// Mutated fixture parts: every outcome is either a refusal, or a result that is the source without the
    /// cuts, parses, has no match left and has exactly the removed elements fewer.
    @Test(.enabled(if: Reference.parts != nil, "python3 is not available"))
    func randomMutationsNeverGiveABrokenResult() throws {
        let parts = try #require(Reference.parts).filter { $0.fixture.contains("_layout.") }
        var random = SplitMix64(state: 0x2_2023_1218)
        let alphabet = Array("<>/='\"!?-[]:& \r\n\tIdrRelationshipageSetupx".utf8)
        var accepted = 0
        var refused = 0
        for part in parts {
            let source = Reference.bytes(part.source)
            for _ in 0..<600 {
                var bytes = source
                for _ in 0...Int.random(in: 0...2, using: &random) {
                    let at = Int.random(in: 0..<bytes.count, using: &random)
                    let byte = alphabet[Int.random(in: 0..<alphabet.count, using: &random)]
                    switch Int.random(in: 0..<3, using: &random) {
                    case 0: bytes[at] = byte
                    case 1: bytes.insert(byte, at: at)
                    default: if bytes.count > 1 { bytes.remove(at: at) }
                    }
                }
                let edits = Reference.edits(part)
                let ranges: [SpliceRange]
                do {
                    ranges = try XMLSplice.locate(edits, in: MemoryByteSource(bytes), limits: ReadLimits())
                } catch {
                    refused += 1
                    continue
                }
                accepted += 1
                let result = try splice(bytes, edits)
                // the result is the source without the cuts
                var kept: [UInt8] = []
                var position = 0
                for range in ranges {
                    kept += bytes[position..<Int(range.offset)]
                    position = Int(range.end)
                }
                kept += bytes[position...]
                #expect(result == kept)
                // nothing left to cut, and only the cut elements are gone
                let zero = edits.map {
                    SpliceEdit(selector: $0.selector, removal: $0.removal, expectedMatches: 0)
                }
                #expect(throws: Never.self) {
                    try XMLSplice.locate(zero, in: MemoryByteSource(result), limits: ReadLimits())
                }
                let removedElements = ranges.filter { $0.kind == .element }.count
                #expect(try elementCount(result) == elementCount(bytes) - removedElements)
            }
        }
        // both kinds of outcome happen, or the test proves little
        #expect(accepted > 100)
        #expect(refused > 100)
    }
}

// MARK: - real books

/// What a pass of edits that match nothing says about every XML part of a set of books.
private struct AgreementTotals {
    var books = 0, parts = 0, agreed = 0, notUTF8 = 0, unreadable = 0
    var notUTF8ByKind: [String: Int] = [:]
    var desynced: [String] = []
}

private func agreement(_ books: [URL]) throws -> AgreementTotals {
    // every tag is still compared with SAX2: the edits only never match
    let nothing = "\u{1}"
    let edits = [
        SpliceEdit(selector: .relationship(id: nothing), removal: .element, expectedMatches: 0),
        SpliceEdit(
            selector: .contentTypeOverride(part: PartName(rawValue: "/" + nothing)), removal: .element,
            expectedMatches: 0),
        SpliceEdit(
            selector: .pageSetup(relationshipIds: [nothing]), removal: .attribute(relationshipID), expectedMatches: 0),
    ]
    let limits = ReadLimits()
    var totals = AgreementTotals()
    for url in books {
        guard let file = try? ReadOnlyFile(url: url), file.size >= 2, try file.bytes(at: 0, count: 2) == [0x50, 0x4B],
            let index = try? ZipArchiveReader.read(file, limits: limits)
        else { continue }
        totals.books += 1
        let package = ZipPackage(
            file: file, index: index, limits: limits,
            budget: DecompressionBudget(limit: limits.maxTotalUncompressedBytes))
        for part in index.parts where ["xml", "rels", "vml"].contains(part.opcExtension) {
            totals.parts += 1
            do {
                _ = try XMLSplice.locate(edits, in: try package.stream(part), limits: limits)
                totals.agreed += 1
            } catch let error as SpliceError {
                switch error {
                case .unsupportedEncoding:
                    totals.notUTF8 += 1
                    let kind =
                        part == .contentTypes ? "content types" : part.opcExtension == "rels" ? "rels" : "other xml"
                    totals.notUTF8ByKind[kind, default: 0] += 1
                case .read: totals.unreadable += 1
                default: totals.desynced.append("\(url.lastPathComponent) \(part.rawValue): \(error)")
                }
            } catch {
                totals.unreadable += 1  // the part could not be opened
            }
        }
    }
    return totals
}

private func books(under root: URL) -> [URL] {
    let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
    return (enumerator?.allObjects as? [URL] ?? [])
        .filter { ["xlsx", "xlsm", "xltx", "xltm", "xlam", "xlsb"].contains($0.pathExtension.lowercased()) }
        .sorted { $0.path < $1.path }
}

@Suite struct XMLSpliceAgreementTests {
    /// The lexer and SAX2 agree on every tag of every XML part of the books in the repository.
    @Test func everyXMLPartOfTheRepositoryBooks() throws {
        let tests = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let roots = ["Corpus/public", "Fixtures"].map { tests.appending(path: $0) }
        let totals = try agreement(roots.flatMap(books(under:)))
        #expect(totals.books > 120)
        #expect(totals.agreed > 1000)
        #expect(totals.desynced.isEmpty, "\(totals.desynced)")
    }

    /// Local corpora (design 1.4, 5.5), absent in CI. Prints numbers only: the private corpus is confidential.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["XLOPT_SPLICE_CORPUS"] != nil))
    func localCorpus() throws {
        let roots = (ProcessInfo.processInfo.environment["XLOPT_SPLICE_CORPUS"] ?? "")
            .split(separator: ":").map { URL(filePath: String($0)) }
        for root in roots {
            let totals = try agreement(books(under: root))
            print(
                "splice agreement \(root.lastPathComponent): books \(totals.books), XML parts \(totals.parts), "
                    + "agreed \(totals.agreed), not UTF-8 \(totals.notUTF8) \(totals.notUTF8ByKind.sorted { $0.key < $1.key }), "
                    + "unreadable \(totals.unreadable), desync \(totals.desynced.count)")
            #expect(totals.desynced.isEmpty)
        }
    }
}
