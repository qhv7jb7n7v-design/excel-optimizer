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

private final class FailingSink: ByteSink {
    struct Full: Error {}
    var bytesWritten: Int64 { 0 }
    func write(_ bytes: UnsafeRawBufferPointer) throws { throw Full() }
}

private final class WriteCountingSink: ByteSink {
    private(set) var bytes: [UInt8] = []
    private(set) var writes = 0
    var bytesWritten: Int64 { Int64(bytes.count) }
    func write(_ chunk: UnsafeRawBufferPointer) throws {
        writes += 1
        bytes.append(contentsOf: chunk)
    }
}

private let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"

private let testVocabulary = XMLVocabulary([
    XMLName(.spreadsheetML, "c"), XMLName(.spreadsheetML, "row"), XMLName(.spreadsheetML, "definedName"),
    XMLName(.packageRelationships, "Relationship"), XMLName(.contentTypes, "Override"),
])

/// The rules of a test, as closures; logs what it saw, in order.
private struct TestDelegate: XMLRewriteDelegate {
    var vocabulary = testVocabulary
    var attributeElements = ["c", "row"]
    /// Names (vocabulary index) whose attributes are asked for.
    var wanted: Set<Int32> = [0, 1]
    var text: (XMLNodeKind, [UInt8]) -> [UInt8]? = { _, _ in nil }
    var attribute: (XMLLexedName, XMLLexedName, [UInt8]) -> [UInt8]? = { _, _, _ in nil }
    var log: [String] = []
    var depth = 0

    mutating func start(_ element: borrowing XMLStartElement) -> Bool {
        depth += 1
        log.append("start \(element.name.map { String($0.rawValue) } ?? "-")")
        return element.name.map { wanted.contains($0.rawValue) } ?? false
    }

    mutating func rewriteAttribute(
        of element: XMLLexedName, _ attribute: XMLLexedName, raw: UnsafeBufferPointer<UInt8>
    ) -> [UInt8]? {
        let prefix = attribute.prefix.isEmpty ? "" : String(decoding: attribute.prefix, as: UTF8.self) + ":"
        log.append(
            "attr \(String(decoding: element.local, as: UTF8.self)).\(prefix)\(String(decoding: attribute.local, as: UTF8.self))"
        )
        return self.attribute(element, attribute, Array(raw))
    }

    mutating func end() {
        depth -= 1
        log.append("end")
    }

    mutating func rewriteText(_ kind: XMLNodeKind, raw: UnsafeBufferPointer<UInt8>) -> [UInt8]? {
        log.append("\(kind) \(String(decoding: raw, as: UTF8.self))")
        return text(kind, Array(raw))
    }
}

/// Letters outside references become "x"; everything else stays: same length, still well-formed.
private func blank(_ bytes: [UInt8]) -> [UInt8] {
    var result: [UInt8] = []
    var index = 0
    while index < bytes.count {
        let byte = bytes[index]
        if byte == UInt8(ascii: "&"), let end = bytes[index...].firstIndex(of: UInt8(ascii: ";")) {
            result.append(contentsOf: bytes[index...end])
            index = end + 1
            continue
        }
        let isLetter = (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
        result.append(isLetter ? UInt8(ascii: "x") : byte)
        index += 1
    }
    return result
}

@discardableResult
private func rewrite(
    _ bytes: [UInt8], _ delegate: inout TestDelegate, sizes: [Int] = [], limits: ReadLimits = ReadLimits(),
    tamper: ((inout [XMLTagLexer.Event], inout [Int: XMLTagLexer.Detail]) -> Void)? = nil
) throws(XMLRewriteError) -> [UInt8] {
    let sink = MemorySink()
    _ = try XMLRewrite.run(
        &delegate, from: ChunkedSource(bytes, sizes: sizes), to: sink, limits: limits, tamper: tamper)
    return sink.bytes
}

private func rewrite(_ text: String, _ delegate: inout TestDelegate, sizes: [Int] = []) throws(XMLRewriteError)
    -> String
{
    String(decoding: try rewrite(Array(text.utf8), &delegate, sizes: sizes), as: UTF8.self)
}

private func failure(_ bytes: [UInt8], _ delegate: TestDelegate, limits: ReadLimits = ReadLimits()) -> XMLRewriteError?
{
    var delegate = delegate
    do {
        _ = try rewrite(bytes, &delegate, limits: limits)
        return nil
    } catch {
        return error
    }
}

private func failure(_ text: String, _ delegate: TestDelegate, limits: ReadLimits = ReadLimits()) -> XMLRewriteError? {
    failure(Array(text.utf8), delegate, limits: limits)
}

private func sheet(_ body: String) -> String {
    "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n<worksheet xmlns=\"\(main)\" xmlns:x=\"urn:x\">"
        + "<sheetData>\(body)</sheetData></worksheet>"
}

// MARK: - tests

@Suite struct XMLRewriteTests {
    private static let mixed = sheet(
        "<row r=\"1\"><c r=\"A1\" t=\"s\"><v>a&amp;b&#x41;&lt;</v></c>"
            + "<c r='B1'><!-- note --><v>12</v>  <![CDATA[ raw <x> ]]></c>"
            + "<c r=\"C1\"><is><t> Привет мир </t></is></c></row>")

    @Test func identityKeepsEveryByte() throws {
        var delegate = TestDelegate()
        let bytes = Array(Self.mixed.utf8)
        #expect(try rewrite(bytes, &delegate) == bytes)
        #expect(
            delegate.log.filter { !$0.hasPrefix("attr") } == [
                "start -", "start -", "start 1", "start 0", "start -", "text a&amp;b&#x41;&lt;", "end", "end",
                "start 0", "comment  note ", "start -", "text 12", "end", "cdata  raw <x> ", "end", "start 0",
                "start -", "start -", "text  Привет мир ", "end", "end", "end", "end", "end",
                "end",
            ])
    }

    @Test func textKindsAreReplacedInPlace() throws {
        var delegate = TestDelegate()
        delegate.text = { _, raw in blank(raw) }
        let result = try rewrite(Self.mixed, &delegate)
        #expect(
            result
                == sheet(
                    "<row r=\"1\"><c r=\"A1\" t=\"s\"><v>x&amp;x&#x41;&lt;</v></c>"
                        + "<c r='B1'><!-- xxxx --><v>12</v>  <![CDATA[ xxx <x> ]]></c>"
                        + "<c r=\"C1\"><is><t> Привет мир </t></is></c></row>"))
    }

    @Test func everyCutOfTheInputGivesTheSameResult() throws {
        let bytes = Array(Self.mixed.utf8)
        var reference = TestDelegate()
        reference.text = { _, raw in blank(raw) }
        reference.attribute = { _, _, raw in blank(raw) }
        let expected = try rewrite(bytes, &reference)
        for size in 1...bytes.count {
            var delegate = TestDelegate()
            delegate.text = { _, raw in blank(raw) }
            delegate.attribute = { _, _, raw in blank(raw) }
            let result = try rewrite(bytes, &delegate, sizes: [size])
            #expect(result == expected, "cut every \(size) bytes")
            #expect(delegate.log == reference.log, "cut every \(size) bytes")
        }
        for sizes in [[1, 2, 3], [5, 1], [7, 1, 1, 13], [2, 40]] {
            var delegate = TestDelegate()
            delegate.text = { _, raw in blank(raw) }
            delegate.attribute = { _, _, raw in blank(raw) }
            #expect(try rewrite(bytes, &delegate, sizes: sizes) == expected, "cuts \(sizes)")
        }
    }

    @Test func referencesAreNeverSplit() throws {
        // the delegate sees whole nodes, whatever the cut: "&amp;" and "&#x41;" arrive in one piece
        let bytes = Array(Self.mixed.utf8)
        for size in 1...bytes.count {
            var delegate = TestDelegate()
            delegate.text = { _, raw in
                #expect(raw.filter { $0 == UInt8(ascii: "&") }.count == raw.filter { $0 == UInt8(ascii: ";") }.count)
                return nil
            }
            try rewrite(bytes, &delegate, sizes: [size])
            #expect(delegate.log.contains("text a&amp;b&#x41;&lt;"), "cut every \(size) bytes")
        }
    }

    @Test func attributesOfSelectedElementsAreOffered() throws {
        var delegate = TestDelegate()
        delegate.attribute = { _, _, raw in blank(raw) }
        let input = sheet(
            "<row r=\"1\" spans='1:2'><c r=\"A1\" s=\"3\" x:foo=\"bar baz\" x:t='q&amp;q'/></row><other r=\"keep\"/>")
        let result = try rewrite(input, &delegate)
        #expect(
            result
                == sheet(
                    "<row r=\"1\" spans='1:2'><c r=\"x1\" s=\"3\" x:foo=\"xxx xxx\" x:t='x&amp;x'/></row><other r=\"keep\"/>"
                ))
        #expect(
            delegate.log.filter { $0.hasPrefix("attr") } == [
                "attr row.r", "attr row.spans", "attr c.r", "attr c.s", "attr c.x:foo", "attr c.x:t",
            ])
    }

    @Test func namespaceDeclarationsAreAttributesToo() throws {
        var delegate = TestDelegate(attributeElements: ["worksheet"], wanted: [])
        delegate.vocabulary = XMLVocabulary([XMLName(.spreadsheetML, "worksheet")])
        delegate.wanted = [0]
        delegate.attribute = { _, name, raw in name.prefix == Array("xmlns".utf8) ? Array("urn:y".utf8) : nil }
        let result = try rewrite(sheet("<row/>"), &delegate)
        #expect(result.contains("xmlns:x=\"urn:y\""))
        #expect(delegate.log.filter { $0.hasPrefix("attr") } == ["attr worksheet.xmlns", "attr worksheet.xmlns:x"])
    }

    @Test func attributesOfOtherElementsAreNotKept() throws {
        // a name in `attributeElements` that the delegate does not ask for costs nothing and changes nothing
        var delegate = TestDelegate()
        delegate.wanted = []
        delegate.attribute = { _, _, raw in blank(raw) }
        let bytes = Array(Self.mixed.utf8)
        #expect(try rewrite(bytes, &delegate) == bytes)
        #expect(delegate.log.contains { $0.hasPrefix("attr") } == false)
    }

    @Test func askingForAnElementTheLexerDoesNotKeepIsDesync() {
        var delegate = TestDelegate(attributeElements: ["row"])
        delegate.wanted = [0, 1]  // "c" too
        #expect(failure(Self.mixed, delegate) == .desync)
    }

    @Test func aBrokenLexerIsDesync() {
        let bytes = Array(Self.mixed.utf8)
        for flip in 0..<3 {
            var delegate = TestDelegate()
            var done = false
            do {
                _ = try rewrite(bytes, &delegate, sizes: [30]) { events, _ in
                    guard !done, let index = events.firstIndex(where: { $0.kind == .start && $0.ordinal == 2 }) else {
                        return
                    }
                    done = true
                    let event = events[index]
                    switch flip {
                    case 0: events.remove(at: index)
                    case 1:
                        events[index] = XMLTagLexer.Event(
                            kind: .start, ordinal: event.ordinal + 1, depth: event.depth, start: event.start,
                            contentStart: 0, contentEnd: 0, decisive: event.decisive)
                    default:
                        events[index] = XMLTagLexer.Event(
                            kind: .start, ordinal: event.ordinal, depth: event.depth + 1, start: event.start,
                            contentStart: 0, contentEnd: 0, decisive: event.decisive)
                    }
                }
                Issue.record("tampering \(flip) was not noticed")
            } catch {
                #expect(error == .desync, "tampering \(flip)")
            }
        }
    }

    @Test func anOverlongNodeIsTextTooLong() {
        var limits = ReadLimits()
        limits.maxTextAccumulationBytes = 16
        let delegate = TestDelegate()
        let long = String(repeating: "a", count: 17)
        let fits = String(repeating: "a", count: 16)
        #expect(failure(sheet("<c><v>\(long)</v></c>"), delegate, limits: limits) == .textTooLong)
        #expect(failure(sheet("<c><v>\(fits)</v></c>"), delegate, limits: limits) == nil)
        #expect(failure(sheet("<c><![CDATA[\(long)]]></c>"), delegate, limits: limits) == .textTooLong)
        #expect(failure(sheet("<c><![CDATA[\(fits)]]></c>"), delegate, limits: limits) == nil)
        #expect(failure(sheet("<c><!--\(long)--></c>"), delegate, limits: limits) == .textTooLong)
        #expect(failure(sheet("<c><!--\(fits)--></c>"), delegate, limits: limits) == nil)
        #expect(failure(sheet("<c r=\"\(long)\"/>"), delegate, limits: limits) == .textTooLong)
        #expect(failure(sheet("<c r=\"\(fits)\"/>"), delegate, limits: limits) == nil)
        // the value of an element the delegate does not ask for is nobody's business
        #expect(failure(sheet("<other r=\"\(long)\"/>"), delegate, limits: limits) == nil)
        // white space is no text
        #expect(failure(sheet("<c>\(String(repeating: " ", count: 100))<v>1</v></c>"), delegate, limits: limits) == nil)
    }

    @Test func aReplacementOfAnotherLengthIsRefused() {
        var shorter = TestDelegate()
        shorter.text = { _, raw in Array(raw.dropLast()) }
        #expect(failure(Self.mixed, shorter) == .replacementLength)
        var longer = TestDelegate()
        longer.attribute = { _, _, raw in raw + [UInt8(ascii: "x")] }
        #expect(failure(Self.mixed, longer) == .replacementLength)
    }

    @Test func aReplacementThatBreaksTheMarkupIsRefused() {
        var text = TestDelegate()
        text.text = { kind, raw in kind == .text ? raw.map { _ in UInt8(ascii: "<") } : nil }
        #expect(failure(sheet("<c><v>ab</v></c>"), text) == .invalidReplacement)
        var quote = TestDelegate()
        quote.attribute = { _, _, raw in raw.map { _ in UInt8(ascii: "\"") } }
        #expect(failure(sheet("<c r=\"ab\"/>"), quote) == .invalidReplacement)
        var single = TestDelegate()
        single.attribute = { _, _, raw in raw.map { _ in UInt8(ascii: "'") } }
        #expect(failure(sheet("<c r='ab'/>"), single) == .invalidReplacement)
        var comment = TestDelegate()
        comment.text = { kind, raw in kind == .comment ? raw.map { _ in UInt8(ascii: "-") } : nil }
        #expect(failure(sheet("<c><!--ab--></c>"), comment) == .invalidReplacement)
        var cdata = TestDelegate()
        cdata.text = { kind, raw in kind == .cdata ? Array("]]>".utf8.prefix(raw.count)) : nil }
        #expect(failure(sheet("<c><![CDATA[abc]]></c>"), cdata) == .invalidReplacement)
    }

    @Test func onlyUTF8() {
        let delegate = TestDelegate()
        let utf16 = [UInt8]([0xFF, 0xFE]) + Array(sheet("<c/>").utf16).flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
        #expect(failure(utf16, delegate) == .unsupportedEncoding)
        #expect(
            failure("<?xml version=\"1.0\" encoding=\"windows-1251\"?><worksheet xmlns=\"\(main)\"/>", delegate)
                == .unsupportedEncoding)
        let bom = [UInt8]([0xEF, 0xBB, 0xBF]) + Array(sheet("<c><v>ab</v></c>").utf8)
        var identity = TestDelegate()
        #expect((try? rewrite(bom, &identity)) == bom)
    }

    @Test func aPartThatIsNoXMLIsRead() {
        let delegate = TestDelegate()
        #expect(failure("<a><b></a>", delegate) != nil)
        if case .read? = failure("<worksheet xmlns=\"\(main)\"><c></worksheet>", delegate) {
        } else {
            Issue.record("expected .read")
        }
        #expect(
            failure("<?xml version=\"1.0\"?><!DOCTYPE a [<!ENTITY e \"x\">]><a>&e;</a>", delegate)
                == .read(.dtdForbidden))
    }

    @Test func aFailingSinkIsReported() {
        var delegate = TestDelegate()
        do {
            _ = try XMLRewrite.run(
                &delegate, from: MemoryByteSource(Array(Self.mixed.utf8)), to: FailingSink(), limits: ReadLimits())
            Issue.record("expected the sink's error")
        } catch {
            guard case .sink(let inner) = error, inner is FailingSink.Full else {
                Issue.record("wrong error \(error)")
                return
            }
        }
    }

    @Test func outputFollowsTheInput() throws {
        // a big part is written while it is read, not at the end
        let cells = (0..<4000).map { "<c r=\"A\($0)\" t=\"s\"><v>value \($0) &amp; more</v></c>" }.joined()
        let bytes = Array(sheet("<row r=\"1\">\(cells)</row>").utf8)
        var limits = ReadLimits()
        limits.xmlChunkBytes = 1024
        var delegate = TestDelegate()
        delegate.text = { _, raw in blank(raw) }
        let sink = WriteCountingSink()
        let summary = try XMLRewrite.run(&delegate, from: MemoryByteSource(bytes), to: sink, limits: limits)
        #expect(summary.bytes == Int64(bytes.count))
        #expect(sink.bytes.count == bytes.count)
        #expect(summary.replacedNodes == 4000)
        #expect(sink.writes > bytes.count / 4096)
        #expect(sink.bytes.count == bytes.count)
        #expect(String(decoding: sink.bytes, as: UTF8.self).contains("<v>xxxxx 17 &amp; xxxx</v>"))
    }

    // MARK: the corpora

    @Test func identityOnEveryXMLPartOfFixturesAndPublicCorpus() throws {
        let roots = [Fixtures.root, Fixtures.root.deletingLastPathComponent().appending(path: "Corpus/public")]
        let extensions: Set = ["xlsx", "xlsm", "xltx", "xltm", "xlam"]
        var parts = 0
        var books = 0
        var foreign = 0
        for root in roots {
            let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
            for case let url as URL in enumerator?.allObjects ?? [] where extensions.contains(url.pathExtension) {
                let (count, other) = try identity(of: url)
                parts += count
                foreign += other
                if count > 0 { books += 1 }
            }
        }
        #expect(books > 50)
        #expect(parts > 500)
        _ = foreign
    }

    private func identity(of url: URL) throws -> (parts: Int, foreign: Int) {
        let limits = ReadLimits()
        guard let file = try? ReadOnlyFile(url: url), let index = try? ZipArchiveReader.read(file, limits: limits)
        else { return (0, 0) }
        let package = ZipPackage(
            file: file, index: index, limits: limits,
            budget: DecompressionBudget(limit: limits.maxTotalUncompressedBytes))
        var parts = 0
        var foreign = 0
        for part in index.parts {
            let extensionName = part.rawValue.split(separator: ".").last?.lowercased() ?? ""
            guard ["xml", "rels", "vml"].contains(extensionName), let original = bytes(of: part, in: package) else {
                continue
            }
            // parts libxml2 itself refuses (broken fixtures on purpose) are not the rewriter's business
            guard
                (try? XMLReader(vocabulary: XMLVocabulary([]), limits: limits)
                    .parse(MemoryByteSource(original), handler: Silent())) != nil
            else { continue }
            var plain = TestDelegate()
            var copying = TestDelegate()
            copying.attributeElements = ["c", "row", "definedName", "Relationship", "Override"]
            copying.wanted = [0, 1, 2, 3, 4]
            copying.text = { _, raw in raw }
            copying.attribute = { _, _, raw in raw }
            for var delegate in [plain, copying] {
                do {
                    let result = try rewrite(original, &delegate, sizes: [4096, 1, 777])
                    #expect(result == original, "\(url.lastPathComponent) \(part.rawValue)")
                } catch {
                    if error == .unsupportedEncoding {
                        foreign += 1
                    } else {
                        Issue.record("\(url.lastPathComponent) \(part.rawValue): \(error)")
                    }
                }
            }
            parts += 1
            plain.log = []
        }
        return (parts, foreign)
    }

    private func bytes(of part: PartName, in package: ZipPackage) -> [UInt8]? {
        guard let stream = try? package.stream(part) else { return nil }
        var result: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        while true {
            guard let count = try? buffer.withUnsafeMutableBytes({ try stream.read(into: $0) }) else { return nil }
            if count == 0 { return result }
            result.append(contentsOf: buffer[..<count])
        }
    }

    private final class Silent: XMLEventHandler {
        func start(_ element: borrowing XMLStartElement) -> XMLDirective { .proceed }
    }
}
