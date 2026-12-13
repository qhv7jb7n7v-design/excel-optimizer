import Foundation
import Testing

@testable import XLCore
@testable import XLPackage

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

/// "Отчёт" in windows-1251 and "café" in ISO-8859-1: bytes that are not UTF-8.
private let foreign: [(name: String, text: [UInt8])] = [
    ("windows-1251", [0xCE, 0xF2, 0xF7, 0xB8, 0xF2]),
    ("ISO-8859-1", [0x63, 0x61, 0x66, 0xE9]),
]

private func preflighted(_ parts: [PackagePart]) async throws -> PreflightResult {
    try await withFile(zip(parts), extension: "xlsx") {
        await preflight($0, limits: ReadLimits(), log: SilentLog())
    }
}

@Suite struct EncodingTests {
    @Test(arguments: foreign.indices, [0, 8])
    func aPartInAForeignEncodingForbidsWriting(which: Int, method: Int) async throws {
        let (name, text) = foreign[which]
        var parts = smallWorkbook()
        let xml = Array("<?xml version=\"1.0\" encoding=\"\(name)\"?><a>".utf8) + text + Array("</a>".utf8)
        parts[4].data = xml
        if method == 8 {  // one stored deflate block
            let length = [UInt8(truncatingIfNeeded: xml.count), UInt8(truncatingIfNeeded: xml.count >> 8)]
            parts[4].data = [0x01] + length + length.map { ~$0 } + xml
            parts[4].method = 8
            parts[4].declaredSize = xml.count
            parts[4].crc = UInt32(truncatingIfNeeded: crc32(xml))
        }
        let result = try await preflighted(parts)
        #expect(result.context != nil)
        #expect(result.policy.canAnalyze)
        #expect(result.policy.writeBlockers == [.nonStandardEncoding])
        #expect(result.policy.displayVerdict == .analysisOnly)
        #expect(result.findings.map(\.code.rawValue) == ["F-02.nonStandardEncoding"])
        #expect(result.findings.first?.subjects == [.part(PartName(rawValue: "/xl/worksheets/sheet1.xml"))])
    }

    /// The sheet list is read through libxml2's conversion, and the book is still blocked.
    @Test func aForeignWorkbookPartIsStillAnalyzed() async throws {
        var parts = smallWorkbook()
        let head = Array("<?xml version=\"1.0\" encoding=\"windows-1251\"?>".utf8)
        let body = String(decoding: parts[2].data, as: UTF8.self).components(separatedBy: "name=\"S\"")
        let first = try #require(body.first)
        let last = try #require(body.last)
        parts[2].data =
            head + Array(first.utf8) + Array("name=\"".utf8) + foreign[0].text + [0x22]
            + Array(last.utf8)
        let result = try await preflighted(parts)
        let names = result.context?.sheets.entries.map { entry -> String? in
            if case .value(let text) = entry.name { text.value } else { nil }
        }
        #expect(names == ["Отчёт"])
        #expect(result.policy.writeBlockers == [.nonStandardEncoding])
    }

    @Test(arguments: [
        "<a/>", "<?xml version=\"1.0\"?><a/>", "<?xml version=\"1.0\" encoding=\"utf-8\"?><a/>",
        "<?xml version='1.0' encoding = 'UTF-8' standalone='yes'?><a/>",
        "<?xml version=\"1.0\"\r\nencoding=\"Utf-16\"?><a/>",
        "<?xml-stylesheet href=\"a\" encoding=\"windows-1251\"?><a/>", "",
    ])
    func standardEncodings(xml: String) {
        #expect(XMLEncodingSniffer.isUTF8OrUTF16(Array(xml.utf8)))
        #expect(XMLEncodingSniffer.isUTF8OrUTF16([0xEF, 0xBB, 0xBF] + Array(xml.utf8)))
    }

    @Test(arguments: [String.Encoding.utf16LittleEndian, .utf16BigEndian])
    func utf16WithAndWithoutMark(encoding: String.Encoding) throws {
        let mark: [UInt8] = encoding == .utf16LittleEndian ? [0xFF, 0xFE] : [0xFE, 0xFF]
        for (declared, standard) in [("UTF-16", true), ("windows-1251", false)] {
            let text = "<?xml version=\"1.0\" encoding=\"\(declared)\"?><a>я</a>"
            let data = Array(try #require(text.data(using: encoding)))
            #expect(XMLEncodingSniffer.isUTF8OrUTF16(data) == standard)
            #expect(XMLEncodingSniffer.isUTF8OrUTF16(mark + data) == standard)
        }
    }

    @Test(arguments: ["windows-1251", "ISO-8859-1", "UTF-7", "US-ASCII", "UTF-32"])
    func foreignDeclarations(encoding: String) {
        let xml = Array("<?xml version=\"1.0\" encoding=\"\(encoding)\"?><a/>".utf8)
        #expect(!XMLEncodingSniffer.isUTF8OrUTF16(xml))
        #expect(!XMLEncodingSniffer.isUTF8OrUTF16([0xEF, 0xBB, 0xBF] + xml))
    }

    @Test(
        arguments: [
            [0x00, 0x00, 0xFE, 0xFF], [0xFF, 0xFE, 0x00, 0x00], [0x00, 0x00, 0x00, 0x3C], [0x4C, 0x6F, 0xA7, 0x94],
            Array("<?xml version=\"1.0\"".utf8), Array("<?xml version=\"1.0\" encoding=utf-8?>".utf8),
        ] as [[UInt8]])
    func unreadableOrForeignHeads(head: [UInt8]) {
        #expect(!XMLEncodingSniffer.isUTF8OrUTF16(head))
    }
}
