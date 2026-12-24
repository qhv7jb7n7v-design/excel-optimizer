import CXML
import Foundation
import Testing

@testable import XLPackage

/// Collects everything an analyzer could see: all text and all attribute values of the vocabulary.
final class TextCollector: XMLEventHandler {
    var seen = ""
    var events = 0

    func start(_ element: borrowing XMLStartElement) -> XMLDirective {
        events += 1
        if let id = Names.vocabulary.id(of: XMLName(nil, "r")), let value = element.attribute(id) { seen += value }
        return .collectText
    }

    func text(_ value: String, of name: XMLNameID?, depth: Int) -> XMLDirective {
        seen += value
        return .proceed
    }
}

private func failure(
    _ bytes: [UInt8], _ handler: some XMLEventHandler = TextCollector(), limits: ReadLimits = ReadLimits()
) -> PartReadError? {
    do {
        _ = try XMLReader(vocabulary: Names.vocabulary, limits: limits).parse(
            MemoryByteSource(bytes), handler: handler)
        return nil
    } catch {
        return error
    }
}

private func temporaryCanary(_ text: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: "xlopt-canary-\(UUID().uuidString)")
    try Data(text.utf8).write(to: url)
    return url
}

/// One element per namespace URI, none of them known.
private func manyNamespaces(_ count: Int) -> String {
    "<a>" + (0..<count).map { "<b xmlns=\"urn:\($0)\"/>" }.joined() + "</a>"
}

private let marker = "CANARY-7f3a91"

private func laughs(_ body: String) -> String {
    var dtd = "<!ENTITY l0 \"lol\">"
    for level in 1...9 {
        dtd += "<!ENTITY l\(level) \"" + String(repeating: "&l\(level - 1);", count: 10) + "\">"
    }
    return "<!DOCTYPE a [\(dtd)]>\(body)"
}

@Suite struct XMLSecurityTests {
    @Test func externalFileIsNotDisclosed() throws {
        let canary = try temporaryCanary(marker)
        defer { try? FileManager.default.removeItem(at: canary) }
        for target in [canary.absoluteString, canary.path(percentEncoded: false), "file:///etc/passwd"] {
            for body in ["<a>&e;</a>", "<a r=\"&e;\"/>"] {
                let collector = TextCollector()
                let xml = "<!DOCTYPE a [<!ENTITY e SYSTEM \"\(target)\">]>\(body)"
                #expect(failure(Array(xml.utf8), collector) == .dtdForbidden)
                #expect(collector.seen == "" && collector.events == 0)
            }
        }
    }

    @Test func parameterEntityAndExternalSubsetAreNotLoaded() throws {
        let canary = try temporaryCanary("<!ENTITY e \"\(marker)\">")
        defer { try? FileManager.default.removeItem(at: canary) }
        for xml in [
            "<!DOCTYPE a [<!ENTITY % p SYSTEM \"\(canary.absoluteString)\"> %p;]><a>&e;</a>",
            "<!DOCTYPE a SYSTEM \"\(canary.absoluteString)\"><a>&e;</a>",
        ] {
            let collector = TextCollector()
            #expect(failure(Array(xml.utf8), collector) == .dtdForbidden)
            #expect(!collector.seen.contains(marker))
        }
    }

    @Test func noNetworkAccess() throws {
        let listener = try #require(LoopbackListener())
        defer { listener.stop() }
        let url = "http://127.0.0.1:\(listener.port)/x"
        for xml in [
            "<!DOCTYPE a [<!ENTITY e SYSTEM \"\(url)\">]><a>&e;</a>",
            "<!DOCTYPE a SYSTEM \"\(url)\"><a/>",
            "<!DOCTYPE a [<!ENTITY % p SYSTEM \"\(url)\"> %p;]><a/>",
            "<!DOCTYPE a [<!ENTITY l \"lol\"><!ENTITY m \"&l;&l;&l;\">]><a r=\"&m;\">&m;</a>",
        ] {
            #expect(failure(Array(xml.utf8)) == .dtdForbidden)
        }
        #expect(!listener.wasContacted)
    }

    @Test(arguments: ["<a>&l9;</a>", "<a r=\"&l9;\"/>"])
    func billionLaughsIsNotExpanded(body: String) {
        let collector = TextCollector()
        let started = Date()
        #expect(failure(Array(laughs(body).utf8), collector) == .dtdForbidden)
        #expect(Date().timeIntervalSince(started) < timeLimitSeconds(1))
        #expect(collector.seen == "")
    }

    /// The nesting limit of the reader: libxml2 has none in SAX mode.
    @Test func deepNestingIsRejected() throws {
        func nested(_ levels: Int) -> [UInt8] {
            Array((String(repeating: "<a>", count: levels) + String(repeating: "</a>", count: levels)).utf8)
        }
        #expect(failure(nested(256)) == nil)
        #expect(failure(nested(257)) == .limitExceeded(.depth))
        #expect(failure(nested(10_000)) == .limitExceeded(.depth))

        // a small compressed file of a huge part is refused at its start
        let bomb = Array(String(repeating: "<a>", count: 4_000_000).utf8)
        let package = try package(ZipBuilder([ZipBuilder.Entry("a.xml", bomb, method: 8)]))
        let stream = try package.stream(PartName(rawValue: "/a.xml"))
        #expect(throws: PartReadError.limitExceeded(.depth)) { try parse(stream) }
        #expect(stream.produced <= 128 << 10)
    }

    /// Each new namespace URI costs the same, and their number is limited.
    @Test func uniqueNamespacesAreLinear() throws {
        let xml = Array(manyNamespaces(80_000).utf8)
        var limits = ReadLimits()
        limits.maxUnknownNamespaces = 100_000
        let started = Date()
        #expect(failure(xml, limits: limits) == nil)
        #expect(Date().timeIntervalSince(started) < timeLimitSeconds(5))

        #expect(failure(xml) == .limitExceeded(.namespaces))
        #expect(failure(Array(manyNamespaces(4_096).utf8)) == nil)
        #expect(failure(Array(manyNamespaces(4_097).utf8)) == .limitExceeded(.namespaces))
    }

    /// Reaching the end of a prefix while looking for the reason does not replace the XML error.
    @Test func prefixKeepsXMLError() throws {
        let xml = Array(("<a><b></a>" + String(repeating: " ", count: 200_000)).utf8)
        let package = try package(ZipBuilder([ZipBuilder.Entry("a.xml", xml, method: 8)]))
        let stream = try package.prefix(PartName(rawValue: "/a.xml"), upTo: 1_024)
        do {
            _ = try parse(stream)
            Issue.record("expected an XML error")
        } catch PartReadError.xml(let line, let column, _) {
            #expect(line == 1 && column == 11)
        }
    }

    /// After an XML error only a bounded part of the rest is read.
    @Test func drainIsBounded() throws {
        // spaces compress far past the ratio limit, which would end the drain before its own bound
        var limits = ReadLimits()
        limits.maxCompressionRatio = 2_000
        var xml = [UInt8](repeating: 0x20, count: 96 << 20)
        xml.replaceSubrange(0..<10, with: Array("<a><b></a>".utf8))
        var entry = ZipBuilder.Entry("a.xml", xml, method: 8)
        entry.crc = 1  // not reached: the error of the XML stands
        let stream = try package(ZipBuilder([entry]), limits: limits).stream(PartName(rawValue: "/a.xml"))
        do {
            _ = try parse(stream)
            Issue.record("expected an XML error")
        } catch PartReadError.xml {
            let drained = stream.produced - Int64(ReadLimits().xmlChunkBytes)
            #expect(drained <= ReadLimits().maxBytesAfterXMLError)
            #expect(!stream.isFinished)
        }
    }

    private func threadCPUSeconds() -> Double {
        var time = timespec()
        clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
        return Double(time.tv_sec) + Double(time.tv_nsec) / 1e9
    }

    /// libxml2 2.9.13 compares attributes of one tag pairwise (quadratic, one call, no cancellation), so it never gets
    /// more than the limit (ADR-0009, item 1). A part of nothing but the longest tags allowed is read in good time.
    @Test func manyAttributesBound() {
        func tag(_ count: Int) -> String { "<b" + (0..<count).map { " a\($0)=\"1\"" }.joined() + "/>" }
        // processor time of this thread: the clock also counts the other work of a busy machine
        let started = threadCPUSeconds()
        #expect(failure(Array(tag(180_000).utf8)) == .limitExceeded(.tag))
        #expect(threadCPUSeconds() - started < timeLimitSeconds(1))
        let allowed = String(repeating: tag(ReadLimits().maxXMLTagAttributes), count: 200)
        #expect(failure(Array("<a>\(allowed)</a>".utf8)) == nil)
        #expect(threadCPUSeconds() - started < timeLimitSeconds(5))
    }

    /// The reader accepts any encoding iconv knows from the declaration; Preflight then forbids writing
    /// (ADR-0009, EncodingTests).
    @Test(arguments: ["ISO-8859-1", "windows-1251", "UTF-7"])
    func foreignEncodingPolicy(encoding: String) {
        let xml = "<?xml version=\"1.0\" encoding=\"\(encoding)\"?><a/>"
        #expect(failure(Array(xml.utf8)) == nil)
    }

    /// A reader that ignores cancellation is still bounded by the limits.
    @Test func stopsOnCancellationFalseIsBounded() async {
        let task = Task { () -> (errors: [PartReadError?], seconds: Double) in
            while !Task.isCancelled { await Task.yield() }
            let started = threadCPUSeconds()  // no suspension from here on: one thread
            let reader = XMLReader(vocabulary: Names.vocabulary, limits: ReadLimits(), stopsOnCancellation: false)
            let inputs = [manyNamespaces(200_000), String(repeating: "<a>", count: 1_000_000)]
            let errors = inputs.map { xml -> PartReadError? in
                do throws(PartReadError) {
                    _ = try reader.parse(MemoryByteSource(Array(xml.utf8)), handler: TextCollector())
                    return nil
                } catch {
                    return error
                }
            }
            return (errors, threadCPUSeconds() - started)
        }
        task.cancel()
        let result = await task.value
        #expect(result.errors == [.limitExceeded(.namespaces), .limitExceeded(.depth)])
        #expect(result.seconds < timeLimitSeconds(10))
    }

    /// A repeated tag compresses about 700:1: the ratio limit stops it; below that limit the size limits would.
    @Test func patternBombIsStoppedByTheRatio() throws {
        let data = Array(String(repeating: "<row/>", count: 11_000_000).utf8)
        let archive = ZipBuilder([ZipBuilder.Entry("a.xml", data, method: 8)])
        var limits = ReadLimits()
        let bomb = try package(archive, limits: limits).stream(PartName(rawValue: "/a.xml"))
        #expect(throws: PartReadError.limitExceeded(.ratio)) { try drain(bomb) }
        #expect(bomb.produced < Int64(data.count) / 2)

        limits.maxCompressionRatio = 1_000
        let whole = try package(archive, limits: limits).stream(PartName(rawValue: "/a.xml"))
        try drain(whole)
        #expect(whole.isFinished && whole.produced == Int64(data.count))

        limits.maxTotalUncompressedBytes = 32 << 20
        let budgeted = try package(archive, limits: limits).stream(PartName(rawValue: "/a.xml"))
        #expect(throws: PartReadError.limitExceeded(.total)) { try drain(budgeted) }
    }

    @Test(arguments: [true, false])
    func utf16(little: Bool) throws {
        func encode(_ text: String) -> [UInt8] {
            (little ? [0xFF, 0xFE] : [0xFE, 0xFF])
                + Array(text.data(using: little ? .utf16LittleEndian : .utf16BigEndian) ?? Data())
        }
        let collector = TextCollector()
        let summary = try XMLReader(vocabulary: Names.vocabulary, limits: ReadLimits()).parse(
            MemoryByteSource(
                encode("<?xml version=\"1.0\" encoding=\"utf-16\"?><DataMashup xmlns=\"urn:x\">я</DataMashup>")),
            handler: collector)
        #expect(summary.rootName?.localName == "DataMashup" && collector.events == 1 && collector.seen == "я")
        #expect(failure(encode("<!DOCTYPE a [<!ENTITY e \"x\">]><a>&e;</a>")) == .dtdForbidden)
    }

    static let broken: [[UInt8]] = {
        let texts = [
            "<a><b></a>", "<a><b>", "<a x=\"1", "<a>", "<a></a><b/>", "<a>&e;</a>", "<p:a/>", "   ", "",
        ]
        var cases: [[UInt8]] = texts.map { Array($0.utf8) }
        let badUTF8: [UInt8] = [0xC3, 0x28]
        cases.append(Array("<a>".utf8) + badUTF8 + Array("</a>".utf8))
        cases.append(Array("<a r=\"".utf8) + badUTF8 + Array("\"/>".utf8))
        cases.append(Array("<a>".utf8) + [0x00] + Array("</a>".utf8))
        return cases
    }()

    @Test(arguments: broken)
    func brokenXMLFailsWithoutCrash(bytes: [UInt8]) {
        guard case .xml = failure(bytes) else {
            Issue.record("expected an XML error, got \(String(describing: failure(bytes)))")
            return
        }
    }

    @Test func errorCarriesPosition() {
        guard case .xml(let line, let column, let offset) = failure(Array("<a>\n<b></a>".utf8)) else {
            Issue.record("expected an XML error")
            return
        }
        #expect(line == 2 && column > 1 && offset > 4)
    }

    @Test func textLimitIsExact() {
        func text(_ count: Int) -> [UInt8] {
            Array("<a>".utf8) + [UInt8](repeating: 0x78, count: count) + Array("</a>".utf8)
        }
        let collector = TextCollector()
        #expect(failure(text(1 << 20), collector) == nil)
        #expect(collector.seen.utf8.count == 1 << 20)
        #expect(failure(text(1 << 20 | 1)) == .limitExceeded(.text))
        // split across elements of one collected subtree
        let half = String(repeating: "x", count: 1 << 19)
        #expect(failure(Array("<a><b>\(half)</b><b>\(half)x</b></a>".utf8)) == .limitExceeded(.text))
    }

    @Test func hugeTextThatNobodyCollectsIsAccepted() throws {
        let xml = Array("<a>".utf8) + [UInt8](repeating: 0x78, count: 20_000_000) + Array("</a>".utf8)
        let summary = try parse(MemoryByteSource(xml))
        #expect(summary.bytesConsumed == Int64(xml.count))
    }

    /// The limit on a tag comes first; without it libxml2 refuses a single token of about 10 MB itself.
    @Test func hugeAttributeIsRejected() {
        let xml =
            Array("<a r=\"".utf8) + [UInt8](repeating: 0x78, count: 20_000_000) + Array("\"/>".utf8)
        #expect(failure(xml) == .limitExceeded(.tag))
        var limits = ReadLimits()
        limits.maxXMLTagBytes = 64 << 20
        guard case .xml = failure(xml, limits: limits) else {
            Issue.record("expected an XML error")
            return
        }
    }

    /// The error of the source comes before the error of the XML (ADR-0003, rule 7).
    @Test(arguments: [UInt16(0), 8], [false, true])
    func crcMismatchIsNotTakenForBrokenXML(method: UInt16, breaksEarly: Bool) throws {
        let body = String(repeating: "<c r=\"A1\"/>", count: 50_000)
        var xml = Array("<a>\(body)</a>".utf8)
        // either the XML itself is fine, or it breaks in the first chunk of a part of many chunks
        if breaksEarly { xml[3] = UInt8(ascii: "<") }
        var entry = ZipBuilder.Entry("a.xml", xml, method: method)
        entry.crc = 1
        let stream = try package(ZipBuilder([entry])).stream(PartName(rawValue: "/a.xml"))
        #expect(throws: PartReadError.crcMismatch) { try parse(stream) }
    }

    @Test func limitsOfTheSourcePassThrough() throws {
        var limits = ReadLimits()
        limits.ratioCheckAfterBytes = 1 << 16
        limits.maxCompressionRatio = 2
        let xml = Array(("<a>" + String(repeating: "<c/>", count: 100_000) + "</a>").utf8)
        let package = try package(ZipBuilder([ZipBuilder.Entry("a.xml", xml, method: 8)]), limits: limits)
        let stream = try package.stream(PartName(rawValue: "/a.xml"))
        #expect(throws: PartReadError.limitExceeded(.ratio)) { try parse(stream) }
    }
}

/// Proof that the checks above are not empty: with a dangerous flag the canary is read and the listener
/// sees a connection. Serialized: the global entity loader is swapped for the duration of a control.
@Suite(.serialized) struct XMLSecurityControls {
    /// Parses with libxml2 directly (DOM, tests only) and returns the text of the document.
    private func text(of xml: String, flags: Int32) -> String {
        Array(xml.utf8CString).withUnsafeBufferPointer { buffer in
            guard let document = xmlReadMemory(buffer.baseAddress, Int32(buffer.count - 1), nil, nil, flags)
            else { return "" }
            defer { xmlFreeDoc(document) }
            // a caller-owned buffer: the global `xmlFree` is not usable under strict concurrency
            let content = xmlBufferCreate()
            defer { xmlBufferFree(content) }
            guard xmlNodeBufGetContent(content, xmlDocGetRootElement(document)) == 0,
                let bytes = xmlBufferContent(content)
            else { return "" }
            return String(cString: bytes)
        }
    }

    // The positive controls need `xmlNewInputFromFile`, which the Linux module map of libxml2
    // does not export (parserInternals.h); they run on macOS, the refusing loader test runs everywhere.
    #if canImport(Darwin)
        /// Entities substituted and the loader of the package taken out.
        private func unsafeText(_ xml: String) -> String {
            LibXML2.ensureInitialized
            let refusing = xmlGetExternalEntityLoader()
            xmlSetExternalEntityLoader { url, _, context in
                guard let url else { return nil }
                return xmlNewInputFromFile(context, url)
            }
            defer { xmlSetExternalEntityLoader(refusing) }
            return text(of: xml, flags: Int32(XML_PARSE_NOENT.rawValue))
        }

        @Test func canaryIsReadableWithNOENT() throws {
            let canary = try temporaryCanary("CONTROL-55")
            defer { try? FileManager.default.removeItem(at: canary) }
            let text = unsafeText("<!DOCTYPE a [<!ENTITY e SYSTEM \"\(canary.absoluteString)\">]><a>&e;</a>")
            #expect(text.contains("CONTROL-55"))
        }

        @Test func listenerSeesAConnectionWithNOENT() throws {
            let listener = try #require(LoopbackListener())
            defer { listener.stop() }
            _ = unsafeText("<!DOCTYPE a [<!ENTITY e SYSTEM \"http://127.0.0.1:\(listener.port)/x\">]><a>&e;</a>")
            #expect(listener.wasContacted)
        }

    #endif

    @Test func theRefusingLoaderBlocksEvenNOENT() throws {
        LibXML2.ensureInitialized
        let canary = try temporaryCanary("CONTROL-77")
        defer { try? FileManager.default.removeItem(at: canary) }
        let xml = "<!DOCTYPE a [<!ENTITY e SYSTEM \"\(canary.absoluteString)\">]><a>&e;</a>"
        let flags = Int32(XML_PARSE_NOENT.rawValue | XML_PARSE_NOERROR.rawValue)
        let text = text(of: xml, flags: flags)
        #expect(!text.contains("CONTROL-77"))
    }
}
