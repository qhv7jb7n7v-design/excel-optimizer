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
