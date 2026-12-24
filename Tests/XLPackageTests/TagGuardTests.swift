import Foundation
import Testing

@testable import XLPackage

/// The limits on one tag (ADR-0009, item 1): a small limit here, so that the inputs stay short.
@Suite struct TagGuardTests {
    fileprivate enum Encoding: CaseIterable {
        case utf8, little, big

        func bytes(_ text: String) -> [UInt8] {
            switch self {
            case .utf8: Array(text.utf8)
            case .little: [0xFF, 0xFE] + text.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
            case .big: [0xFE, 0xFF] + text.utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }
            }
        }
    }

    private final class Counter: XMLEventHandler {
        var starts = 0
        var stopsAt = Int.max

        func start(_ element: borrowing XMLStartElement) -> XMLDirective {
            starts += 1
            return starts == stopsAt ? .stop : .proceed
        }
    }

    private static func limits(bytes: Int = 200, attributes: Int = 10, chunk: Int = 64 << 10) -> ReadLimits {
        var limits = ReadLimits()
        limits.maxXMLTagBytes = bytes
        limits.maxXMLTagAttributes = attributes
        limits.xmlChunkBytes = chunk
        return limits
    }

    private static func outcome(
        _ bytes: [UInt8], _ limits: ReadLimits, _ counter: Counter = Counter()
    ) -> PartReadError? {
        do throws(PartReadError) {
            _ = try XMLReader(vocabulary: XMLVocabulary([]), limits: limits)
                .parse(MemoryByteSource(bytes), handler: counter)
            return nil
        } catch {
            return error
        }
    }

    private static func attributes(_ count: Int) -> String { (0..<count).map { " a\($0)=\"\"" }.joined() }
    private static func tag(length: Int) -> String {
        "<b a=\"" + String(repeating: "x", count: length - 9) + "\"/>"
    }

    /// Everywhere in a chunk and across the seam of two, in every encoding.
    @Test(arguments: [4, 5, 7, 64, 201, 1 << 16])
    func theLimitIsExact(chunk: Int) {
        for encoding in Encoding.allCases {
            for lead in [0, 1, 2, 3, 61, 199, 200, 201, 65_500, 65_535] {
                let space = String(repeating: " ", count: lead)
                for (body, isRefused) in [
                    (Self.tag(length: 200), false), (Self.tag(length: 201), true),
                    ("<b\(Self.attributes(10))/>", false), ("<b\(Self.attributes(11))/>", true),
                    ("<b\(Self.attributes(10))></b>", false), ("<b\(Self.attributes(11))></b>", true),
                ] {
                    let counter = Counter()
                    let error = Self.outcome(
                        encoding.bytes("<a>\(space)\(body)<c/></a>"), Self.limits(chunk: chunk), counter)
                    #expect(error == (isRefused ? .limitExceeded(.tag) : nil), "\(encoding) \(lead) \(isRefused)")
                    #expect(counter.starts == (isRefused ? 1 : 3))
                }
            }
        }
    }

    /// What only looks like a long tag.
    @Test(arguments: [4, 5, 7, 64, 201, 1 << 16])
    func otherMarkupIsNotATag(chunk: Int) {
        let long = String(repeating: "x", count: 500)
        let many = Self.attributes(100)
        let bodies = [
            long, "<b/>\(long)<b/>", "\"\(long)'", "a > b \(many)",
            "<!--\(long)-->", "<!-- <b\(many)> > -> ]]> ?> \(long)-->", "<!--><b\(many)-->",
            "<![CDATA[<b\(many)> > ]> -->\(long)]]>", "<![CDATA[]]]]>", "<![CDATA[<b\(many)]]]>",
            "<?p <b\(many)> > \(long)?>", "<?p?>\(long)", "<!---->\(long)", "<b a='>'/>\(long)",
            "<b a=\"'>\" b='\">'/>\(long)", "<b>!</b>\(long)?", "<b a=\"!?\"/>",
        ]
        for encoding in Encoding.allCases {
            for body in bodies {
                #expect(
                    Self.outcome(encoding.bytes("<a>\(body)</a>"), Self.limits(chunk: chunk)) == nil,
                    "\(encoding) \(body.prefix(40))")
                // and right after it a tag is seen again
                let error = Self.outcome(
                    encoding.bytes("<a>\(body)<b\(Self.attributes(11))/></a>"), Self.limits(chunk: chunk))
                #expect(error == .limitExceeded(.tag), "\(encoding) \(body.prefix(40))")
            }
        }
    }

    @Test(arguments: [4, 64, 1 << 16])
    func everyKindOfTagIsLimited(chunk: Int) {
        let space = String(repeating: " ", count: 200)
        let declarations = (0..<11).map { " xmlns:p\($0)=\"u\"" }.joined()
        for xml in [
            "<a\(Self.attributes(11))/>", "<a\(space)/>", "<a></a\(space)>", "<a\(declarations)/>",
            "<a b='>'\(Self.attributes(10))/>", "<a b=\">\"\(Self.attributes(10))/>",
            "<?xml version=\"1.0\"?><a\(Self.attributes(11))/>", "<!-- c --><a\(Self.attributes(11))/>",
            "<a\(Self.attributes(11))",
        ] {
            #expect(Self.outcome(Array(xml.utf8), Self.limits(chunk: chunk)) == .limitExceeded(.tag), "\(xml)")
        }
    }

    /// A handler that has what it needs is not told of a tag behind it, wherever the chunks end; nor is an error
    /// before the tag replaced.
    @Test(arguments: [4, 64, 1 << 16])
    func onlyWhatIsReadIsJudged(chunk: Int) {
        let counter = Counter()
        counter.stopsAt = 2
        let xml = "<a><b/>\(Self.tag(length: 500))</a>"
        #expect(Self.outcome(Array(xml.utf8), Self.limits(chunk: chunk), counter) == nil)
        guard case .xml = Self.outcome(Array("<a></b>\(Self.tag(length: 500))</a>".utf8), Self.limits(chunk: chunk))
        else {
            Issue.record("expected an XML error")
            return
        }
    }

    /// The bytes of these encodings are not those of ASCII: the tag is looked at after libxml2 has turned it to UTF-8.
    @Test func otherEncodingsAreLimitedToo() {
        // UTF-7: "<" as "+ADw-", the quotes as "+ACI-"
        let hidden = (0..<20_000).map { " a\($0)=+ACI-+ACI-" }.joined()
        let xml = "<?xml version=\"1.0\" encoding=\"UTF-7\"?>+ADw-a\(hidden)/+AD4-"
        #expect(Self.outcome(Array(xml.utf8), ReadLimits()) == .limitExceeded(.tag))
        let latin = "<?xml version=\"1.0\" encoding=\"windows-1251\"?><a\(Self.attributes(11))/>"
        #expect(Self.outcome(Array(latin.utf8), Self.limits()) == .limitExceeded(.tag))
        let short = "<?xml version=\"1.0\" encoding=\"UTF-7\"?>+ADw-a b=+ACI-+ACI-/+AD4-"
        #expect(Self.outcome(Array(short.utf8), ReadLimits()) == nil)
    }

    /// Random markup against a plain reading of every character, in random chunks.
    @Test func agreesWithAPlainReading() {
        var random = SystemRandomNumberGenerator()
        let pieces = [
            "<b>", "</b>", "<b", " x=\"", "\"", "'", " y='", ">", "/>", "<!--", "-->", "--", "<![CDATA[", "]]>", "]",
            "<?p ",
            "?>", "?", "!", "text", " ", "=", " x=''", " y=\"\"", " z=\"--\"", " x='>'", "<", "<!", "<![CD",
            "aaaaaaaaaaaaaaaa",
        ]
        var refused = 0
        for round in 0..<4_000 {
            let text = (0..<Int.random(in: 1...40, using: &random)).map { _ in
                pieces.randomElement(using: &random) ?? ""
            }.joined()
            let limits = Self.limits(bytes: Int.random(in: 5...60, using: &random), attributes: 1 + round % 5)
            let wanted = Self.plain(Array(text.utf8), limits)
            if wanted != nil { refused += 1 }
            for encoding in Encoding.allCases {
                let bytes = encoding.bytes(text)
                var tags = bytes.withUnsafeBytes { TagGuard(limits: limits, head: $0) }
                var found: Int?
                var offset = 0
                while offset < bytes.count, found == nil {
                    let end = min(offset + Int.random(in: 1...50, using: &random), bytes.count)
                    found = bytes[offset..<end].withUnsafeBytes { tags.scan($0) }
                    if let place = found, place > 0 { #expect(offset + place == wanted.map(encoding.place)) }
                    offset = end
                }
                #expect((found != nil) == (wanted != nil), "\(encoding) \(limits.maxXMLTagBytes) \(text)")
            }
        }
        #expect(refused > 150 && refused < 3_600, "\(refused)")
    }

    /// Where the first tag past the limits starts.
    private static func plain(_ text: [UInt8], _ limits: ReadLimits) -> Int? {
        func has(_ word: String, _ at: Int) -> Bool { text[at...].starts(with: Array(word.utf8)) }
        func end(_ word: String, _ from: Int) -> Int {
            (from..<max(from, text.count)).first { has(word, $0) }.map { $0 + word.utf8.count } ?? text.count
        }
        var index = 0
        while index < text.count {
            if has("<!--", index) {
                index = end("-->", index + 4)
            } else if has("<![CDATA[", index) {
                index = end("]]>", index + 9)
            } else if has("<?", index) {
                index = end("?>", index + 2)
            } else if text[index] == UInt8(ascii: "<") {
                let start = index
                var (quote, count): (UInt8, Int) = (0, 0)
                index += 1
                while index < text.count, text[index] != UInt8(ascii: "<") {
                    let byte = text[index]
                    index += 1
                    if quote != 0 {
                        if byte == quote { quote = 0 }
                    } else if byte == UInt8(ascii: "\"") || byte == UInt8(ascii: "'") {
                        (quote, count) = (byte, count + 1)
                    }
                    if index - start > limits.maxXMLTagBytes || count > limits.maxXMLTagAttributes { return start }
                    if quote == 0, byte == UInt8(ascii: ">") { break }
                }
            } else {
                index += 1
            }
        }
        return nil
    }
}

extension TagGuardTests.Encoding {
    fileprivate func place(_ index: Int) -> Int { self == .utf8 ? index : 2 + index * 2 }
}
