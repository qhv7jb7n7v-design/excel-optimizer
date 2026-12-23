import Foundation
import Testing

@testable import XLPackage

enum Names {
    static let list: [XMLName] = [
        XMLName(.spreadsheetML, "worksheet"), XMLName(.spreadsheetML, "sheetData"), XMLName(.spreadsheetML, "row"),
        XMLName(.spreadsheetML, "c"), XMLName(.spreadsheetML, "v"), XMLName(.spreadsheetML, "t"),
        XMLName(nil, "r"), XMLName(nil, "s"), XMLName(.officeRelationships, "id"),
    ]
    static let vocabulary = XMLVocabulary(list)
    static let transitional = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
    static let strict = "http://purl.oclc.org/ooxml/spreadsheetml/main"
}

/// Writes down every event; directives by element name.
final class Recorder: XMLEventHandler {
    var events: [String] = []
    var directives: [String: XMLDirective] = [:]
    var textDirective = XMLDirective.proceed
    var endDirectives: [String: XMLDirective] = [:]

    private func label(_ id: XMLNameID?) -> String {
        id.map { Names.list[Int($0.rawValue)].localName } ?? "?"
    }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        let name = label(element.name)
        var line = "<\(name) \(element.depth)"
        for attribute in ["r", "s", "id"] {
            let namespace: XMLNamespace? = attribute == "id" ? .officeRelationships : nil
            if let id = Names.vocabulary.id(of: XMLName(namespace, attribute)), let value = element.attribute(id) {
                let present = element.hasAttribute(id)
                #expect(present)
                line += " \(attribute)=\(value)"
            }
        }
        events.append(line)
        return directives[name] ?? .proceed
    }

    func end(_ name: XMLNameID?, depth: Int) -> XMLDirective {
        events.append(">\(label(name))")
        return endDirectives[label(name)] ?? .proceed
    }

    func text(_ value: String, of name: XMLNameID?, depth: Int) -> XMLDirective {
        events.append("'\(value)'")
        return textDirective
    }
}

func parse(
    _ source: some ByteSource, _ recorder: Recorder = Recorder(), limits: ReadLimits = ReadLimits()
) throws -> XMLParseSummary {
    try XMLReader(vocabulary: Names.vocabulary, limits: limits).parse(source, handler: recorder)
}

func parse(_ xml: String, _ recorder: Recorder = Recorder(), limits: ReadLimits = ReadLimits()) throws
    -> XMLParseSummary
{
    try parse(MemoryByteSource(Array(xml.utf8)), recorder, limits: limits)
}

private func sheet(_ namespace: String, _ body: String) -> String {
    "<x:worksheet xmlns:x=\"\(namespace)\">\(body)</x:worksheet>"
}

@Suite struct XMLReaderTests {
    @Test(
        arguments: [
            (Names.transitional, Conformance.transitional), (Names.strict, .strict),
        ], [1, 4, 7, 65_536])
    func transitionalAndStrictGiveTheSameNames(variant: (String, Conformance), chunk: Int) throws {
        var limits = ReadLimits()
        limits.xmlChunkBytes = chunk
        let recorder = Recorder()
        let xml = """
            <x:worksheet xmlns:x="\(variant.0)" xmlns:f="urn:foreign"><x:sheetData><x:row r="1">
            <x:c r="A1" s="2"/><x:c f:s="9" f:r="no"/><f:c r="B1"/></x:row></x:sheetData></x:worksheet>
            """
        let summary = try parse(xml, recorder, limits: limits)
        #expect(
            recorder.events == [
                "<worksheet 0", "<sheetData 1", "<row 2 r=1", "<c 3 r=A1 s=2", ">c", "<c 3", ">c",
                "<? 3 r=B1", ">?", ">row", ">sheetData", ">worksheet",
            ])
        #expect(summary.rootName == XMLName(.spreadsheetML, "worksheet"))
        #expect(summary.rootConformance == variant.1)
        #expect(!summary.stoppedEarly && !summary.cancelled)
        #expect(summary.bytesConsumed == Int64(xml.utf8.count))
    }

    @Test func relationshipAttributeAndUnknownRoot() throws {
        let recorder = Recorder()
        let summary = try parse(
            "<a xmlns=\"urn:x\" xmlns:r=\"http://purl.oclc.org/ooxml/officeDocument/relationships\" r:id=\"rId1\"/>",
            recorder)
        #expect(recorder.events == ["<? 0 id=rId1", ">?"])
        guard case .other = summary.rootName?.namespace else {
            Issue.record("unknown namespace expected")
            return
        }
        #expect(summary.rootConformance == nil)
    }

    @Test func predefinedEntitiesAndCharacterReferences() throws {
        let recorder = Recorder()
        recorder.directives["t"] = .collectText
        let xml = sheet(
            Names.transitional,
            "<x:t r=\"a&amp;b&lt;c&gt;d&quot;e&apos;&#38;#38;&#x410;\">1&amp;2 <![CDATA[<3&>]]> &#38;#38; &#x410;</x:t>"
        )
        _ = try parse(xml, recorder)
        #expect(recorder.events[1] == "<t 1 r=a&b<c>d\"e'&#38;А")
        #expect(recorder.events[2] == "'1&2 <3&> &#38; А'")
    }

    @Test func whitespaceAndNestedText() throws {
        let recorder = Recorder()
        recorder.directives["row"] = .collectText
        recorder.directives["c"] = .collectText  // nested: no effect
        _ = try parse(sheet(Names.transitional, "<x:row> <x:c> a </x:c>\n<x:v>b</x:v></x:row><x:t>out</x:t>"), recorder)
        #expect(recorder.events.contains("'  a \nb'"))
        #expect(recorder.events.filter { $0.hasPrefix("'") }.count == 1)
    }

    @Test func emptyAndSpaceOnlyText() throws {
        let recorder = Recorder()
        recorder.directives["t"] = .collectText
        _ = try parse(sheet(Names.transitional, "<x:t xml:space=\"preserve\">   </x:t><x:t/>"), recorder)
        #expect(recorder.events.filter { $0.hasPrefix("'") } == ["'   '", "''"])
    }

    @Test func skipChildren() throws {
        let recorder = Recorder()
        recorder.directives["sheetData"] = .skipChildren
        _ = try parse(
            sheet(Names.transitional, "<x:sheetData><x:row><x:c/></x:row></x:sheetData><x:c r=\"Z\"/>"), recorder)
        #expect(
            recorder.events == ["<worksheet 0", "<sheetData 1", ">sheetData", "<c 1 r=Z", ">c", ">worksheet"])
    }

    @Test(arguments: ["start", "end", "text"])
    func stopsEarly(at: String) throws {
        let body = "<x:v>1</x:v>" + String(repeating: "<x:row><x:c/></x:row>", count: 100_000)
        let recorder = Recorder()
        switch at {
        case "start": recorder.directives["v"] = .stop
        case "end": recorder.endDirectives["v"] = .stop
        default:
            recorder.directives["v"] = .collectText
            recorder.textDirective = .stop
        }
        let source = MemoryByteSource(Array(sheet(Names.transitional, body).utf8))
        let summary = try parse(source, recorder)
        #expect(summary.stoppedEarly && summary.rootName?.localName == "worksheet")
        #expect(source.produced <= ReadLimits().xmlChunkBytes)
        #expect(!recorder.events.contains { $0.hasPrefix("<row") })
    }

    @Test(arguments: [UInt16(0), 8])
    func readsFromAPartStream(method: UInt16) throws {
        let body = String(repeating: "<x:row><x:c r=\"A1\"/></x:row>", count: 20_000)
        let xml = Array(sheet(Names.transitional, body).utf8)
        let package = try package(ZipBuilder([ZipBuilder.Entry("s.xml", xml, method: method)]))
        let stream = try package.stream(PartName(rawValue: "/s.xml"))
        let recorder = Recorder()
        let summary = try parse(stream, recorder)
        #expect(recorder.events.filter { $0.hasPrefix("<c ") }.count == 20_000)
        #expect(stream.isFinished && summary.bytesConsumed == Int64(xml.count))
    }

    @Test func cancellationBetweenChunks() async throws {
        var limits = ReadLimits()
        limits.xmlChunkBytes = 64
        let xml = sheet(Names.transitional, String(repeating: "<x:c/>", count: 1000))
        let task = Task { [limits] in
            while !Task.isCancelled { await Task.yield() }
            return try parse(xml, limits: limits)
        }
        task.cancel()
        let summary = try await task.value
        #expect(summary.cancelled && !summary.stoppedEarly)
        #expect(summary.bytesConsumed < 200)
    }

    /// Power Pivot writes such URIs into customXml: libxml2 complains, the document is still well formed.
    @Test(arguments: ["http://gemini/pivotcustomization/TableXML_Диапазон 1", "relative/uri", "with space"])
    func oddNamespaceURIsAreAccepted(uri: String) throws {
        let recorder = Recorder()
        let summary = try parse("<a xmlns=\"\(uri)\"><b/></a>", recorder)
        #expect(recorder.events == ["<? 0", "<? 1", ">?", ">?"])
        #expect(summary.rootName?.localName == "a")
    }

    @Test func namespaceResolution() {
        #expect(XMLNamespace.resolve(Names.strict) == (.spreadsheetML, .strict))
        #expect(
            XMLNamespace.resolve("http://schemas.openxmlformats.org/package/2006/relationships")
                == (.packageRelationships, nil))
        #expect(XMLNamespace.resolve("urn:x") == (.other(0), nil))
    }
}

// MARK: - text between tags, all attributes

/// Writes the text runs down between the tags.
private final class RunRecorder: XMLEventHandler {
    var events: [String] = []
    var attributes: [String] = []
    var isOn = true
    /// Runs are wanted only outside this element.
    var quiet: String?
    var stopsAt: String?
    var directives: [String: XMLDirective] = [:]
    private var quietDepth: Int?

    var wantsTextRuns: Bool { isOn && quietDepth == nil }

    private func label(_ id: XMLNameID?) -> String {
        id.map { Names.list[Int($0.rawValue)].localName } ?? "?"
    }

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        let name = label(element.name)
        events.append("<\(name)")
        if name == quiet { quietDepth = element.depth }
        element.forEachAttribute { name, namespace, value in
            let space =
                switch namespace {
                case nil: ""
                case .other: "other:"
                case .officeRelationships: "r:"
                default: "known:"
                }
            attributes.append("\(space)\(label(name))=\(value)")
        }
        return directives[name] ?? .proceed
    }

    func end(_ name: XMLNameID?, depth: Int) -> XMLDirective {
        if quietDepth == depth { quietDepth = nil }
        events.append(">")
        return .proceed
    }

    func text(_ value: String, of name: XMLNameID?, depth: Int) -> XMLDirective {
        events.append("'\(value)'")
        return .proceed
    }

    func textRun(_ value: String, depth: Int) -> XMLDirective {
        events.append("\(depth) \(value)")
        return value == stopsAt ? .stop : .proceed
    }
}

private func utf16(_ text: String, bigEndian: Bool = false) -> [UInt8] {
    let units = text.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
    let bytes: [UInt8] = [0xFF, 0xFE] + units
    return bigEndian ? stride(from: 0, to: bytes.count, by: 2).flatMap { [bytes[$0 + 1], bytes[$0]] } : bytes
}

private func runs(
    _ bytes: [UInt8], _ recorder: RunRecorder = RunRecorder(), limits: ReadLimits = ReadLimits()
) throws -> [String] {
    _ = try XMLReader(vocabulary: Names.vocabulary, limits: limits).parse(MemoryByteSource(bytes), handler: recorder)
    return recorder.events
}

@Suite struct XMLTextRunTests {
    /// Every way a text can come in pieces, in chunks of any length and in each encoding.
    @Test(
        arguments: [
            ("Имя_1+Name😀", "Имя_1+Name😀"),
            ("Na&#109;e&amp;&#x418;мя&lt;", "Name&Имя<"),
            ("Na<![CDATA[me<&]]>x<![CDATA[]]>y", "Name<&xy"),
            ("Na<!-- <b> --><!---->me", "Name"),
            ("Na<?go on?>me", "Name"),
            ("&#78;<!--a--><![CDATA[a]]><?p?>me", "Name"),
            ("a\r\nb\rc", "a\nb\nc"),
        ], [1, 2, 3, 5, 4096])
    func aRunIsTheWholeText(text: (source: String, value: String), chunk: Int) throws {
        var limits = ReadLimits()
        limits.xmlChunkBytes = chunk
        let xml = sheet(Names.transitional, "<x:t>\(text.source)</x:t>")
        let expected = ["<worksheet", "<t", "1 \(text.value)", ">", ">"]
        #expect(try runs(Array(xml.utf8), limits: limits) == expected)
        #expect(try runs(utf16(xml), limits: limits) == expected)
        #expect(try runs(utf16(xml, bigEndian: true), limits: limits) == expected)
    }

    /// Only a tag ends a run; the texts around a child stay apart.
    @Test func tagsSplitTheText() throws {
        let xml = "<a xmlns=\"urn:x\">one<b>two</b>three<c/>four<d></d></a>"
        #expect(
            try runs(Array(xml.utf8)) == [
                "<?", "0 one", "<?", "1 two", ">", "0 three", "<?", ">", "0 four", "<?", ">", ">",
            ])
    }

    @Test func collectedTextComesAsBefore() throws {
        let recorder = RunRecorder()
        recorder.directives["c"] = .collectText
        let xml = sheet(Names.transitional, "<x:c>a<x:v>b</x:v>c</x:c>")
        #expect(
            try runs(Array(xml.utf8), recorder) == [
                "<worksheet", "<c", "1 a", "<v", "2 b", ">", "1 c", "'abc'", ">", ">",
            ])
        recorder.events = []
        recorder.isOn = false
        #expect(try runs(Array(xml.utf8), recorder) == ["<worksheet", "<c", "<v", ">", "'abc'", ">", ">"])
    }

    @Test func turnedOffAndSkippedParts() throws {
        let xml = Array(sheet(Names.transitional, "x<x:sheetData>a<x:row>b</x:row>c</x:sheetData>y").utf8)
        let quiet = RunRecorder()
        quiet.quiet = "sheetData"
        #expect(try runs(xml, quiet) == ["<worksheet", "0 x", "<sheetData", "<row", ">", ">", "0 y", ">"])
        let skipping = RunRecorder()
        skipping.directives["sheetData"] = .skipChildren
        #expect(try runs(xml, skipping) == ["<worksheet", "0 x", "<sheetData", ">", "0 y", ">"])
        let stopping = RunRecorder()
        stopping.stopsAt = "a"
        #expect(try runs(xml, stopping) == ["<worksheet", "0 x", "<sheetData", "1 a"])
    }

    /// The limit is for one run, in however many pieces it comes; past it the part is not read, as with `.collectText`.
    @Test(arguments: ["12345678", "1234<!-- -->5678", "1234<![CDATA[5678]]>", "1234&#53;678"], [2, 4096])
    func theLimitIsAnError(text: String, chunk: Int) throws {
        var limits = ReadLimits()
        limits.xmlChunkBytes = chunk
        limits.maxTextAccumulationBytes = 8
        let two = Array(sheet(Names.transitional, "<x:t>\(text)</x:t><x:t>\(text)</x:t>").utf8)
        #expect(try runs(two, limits: limits).count { $0 == "1 12345678" } == 2)
        limits.maxTextAccumulationBytes = 7
        #expect(throws: PartReadError.limitExceeded(.text)) { try runs(two, limits: limits) }
        let off = RunRecorder()
        off.isOn = false
        #expect(try runs(two, off, limits: limits).count == 6)
    }

    @Test func everyAttribute() throws {
        let xml = """
            <x:c xmlns:x="\(Names.transitional)" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" \
            xmlns:u="urn:u" xmlns:w="urn:w" r="A1" new="a &amp; b&#33;" r:id="rId1" r:other="2" u:r="x&#10;y" \
            w:thing='"' x:s="1" xml:space="preserve"/>
            """
        for bytes in [Array(xml.utf8), utf16(xml)] {
            let recorder = RunRecorder()
            _ = try runs(bytes, recorder)
            #expect(
                recorder.attributes == [
                    "r=A1", "?=a & b!", "r:id=rId1", "r:?=2", "other:?=x\ny", "other:?=\"", "known:?=1",
                    "other:?=preserve",
                ])
        }
    }
}

@Suite struct XMLNamedAttributeTests {
    /// Names and namespaces come as they are written, whether the vocabulary knows them or not.
    @Test func everyAttributeWithItsLocalNameAndURI() throws {
        final class Handler: XMLEventHandler {
            var found: [String] = []
            func start(_ element: borrowing XMLStartElement) -> XMLDirective {
                element.forEachNamedAttribute { name, uri, value in
                    found.append("\(uri ?? "-") \(name) \(value)")
                }
                return .proceed
            }
        }
        let xml = "<a xmlns=\"urn:main\" xmlns:p=\"urn:other\" dataCellStyle=\"x &amp; y\" p:uid=\"{1}\"/>"
        let handler = Handler()
        _ = try XMLReader(vocabulary: XMLVocabulary([]), limits: ReadLimits())
            .parse(MemoryByteSource(Array(xml.utf8)), handler: handler)
        #expect(handler.found == ["- dataCellStyle x & y", "urn:other uid {1}"])
    }
}
