import Foundation
import Testing

@testable import XLPackage

/// The kinds `text` and `name` of a patch, and the escaping (design 7.1, Т5).
struct XMLTextPatchTests {
    private static func apply(_ patches: [SplicePatch], to text: String, chunk: Int = 7) throws -> String? {
        var list = SplicePatchList()
        for patch in patches { try list.add(patch) }
        let source = PatchedSource(MemoryByteSource(Array(text.utf8)), patches: list)
        var result: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: chunk)
        while true {
            let count = try? buffer.withUnsafeMutableBytes { try source.read(into: $0) }
            guard let count else {
                #expect(source.spliceFailure == .desync)
                return nil
            }
            if count == 0 { return String(decoding: result, as: UTF8.self) }
            result += buffer[..<count]
        }
    }

    private static func range(_ piece: String, in text: String) throws -> Range<Int64> {
        let found = try #require(text.range(of: piece))
        let start = text.utf8.distance(from: text.startIndex, to: found.lowerBound)
        return Int64(start)..<Int64(start + piece.utf8.count)
    }

    @Test func escapesWhatXMLNeeds() {
        func text(_ value: String) -> String? { XMLEscape.text(value).map { String(decoding: $0, as: UTF8.self) } }
        func value(_ value: String, _ quote: Character = "\"") -> String? {
            XMLEscape.attribute(value, quote: quote.asciiValue ?? 0).map { String(decoding: $0, as: UTF8.self) }
        }
        #expect(text("a<b>&\"'\t\n\r]]>é😀") == "a&lt;b&gt;&amp;\"'\t\n&#13;]]&gt;é😀")
        #expect(value("a<\"'\t\n\r") == "a&lt;&quot;'&#9;&#10;&#13;")
        #expect(value("\"'", "'") == "\"&#39;")
        for bad in ["\u{0}", "a\u{1}", "\u{B}", "\u{1F}", "\u{FFFE}", "\u{FFFF}"] {
            #expect(text(bad) == nil && value(bad) == nil)
        }
    }

    @Test(arguments: [1, 2, 3, 7, 4096]) func textAndNamesAreReplaced(chunk: Int) throws {
        let source = "<a:x k=\"1\">old</a:x><b></b>"
        let old = try Self.range("old", in: source)
        let empty = try Self.range("</b>", in: source).lowerBound
        let names = [Int64(1)..<4, old.upperBound + 2..<old.upperBound + 5]
        let patches =
            names.map { SplicePatch(.name, $0, replacement: Array("x".utf8)) } + [
                SplicePatch(.text, old, replacement: Array("1&lt;2".utf8)),
                SplicePatch(.text, empty..<empty, replacement: Array("new".utf8)),
            ]
        #expect(try Self.apply(patches, to: source, chunk: chunk) == "<x k=\"1\">1&lt;2</x><b>new</b>")
        #expect(try Self.apply([SplicePatch(.text, old)], to: source, chunk: chunk) == "<a:x k=\"1\"></a:x><b></b>")
    }

    @Test func aPatchOfAnotherFormIsRefused() {
        let texts = ["<", ">", "a&b", "&nbsp;", "\r", "\u{1}", "&lt"]
        for text in texts {
            var list = SplicePatchList()
            #expect(throws: SplicePatchError.malformed, "\(text)") {
                try list.add(SplicePatch(.text, 1..<2, replacement: Array(text.utf8)))
            }
        }
        for name in ["", "a:b:c", ":a", "a:", "1a", "a b", "a>", "a/", "-a"] {
            var list = SplicePatchList()
            #expect(throws: SplicePatchError.malformed, "\(name)") {
                try list.add(SplicePatch(.name, 1..<2, replacement: Array(name.utf8)))
            }
        }
    }

    @Test func aWrongOffsetIsNoticedWhileCopying() throws {
        let source = "<a>one<!--c-->two</a><b k=\"v/x\"/>"
        let new = Array("n".utf8)
        // begins or ends beside the tag, has markup inside, is a tag, is no text
        for range in [Int64(4)..<6, 3..<5, 3..<17, 2..<6, 5..<5] {
            #expect(try Self.apply([SplicePatch(.text, range, replacement: new)], to: source) == nil, "\(range)")
        }
        // not after "<" or "</", only a part of the name, more than the name
        for range in [Int64(4)..<5, 21..<22, 22..<24, 23..<24] {
            #expect(try Self.apply([SplicePatch(.name, range, replacement: new)], to: source) == nil, "\(range)")
        }
    }
}
