import Foundation
import Testing

@testable import XLModules

@Suite struct MentionPartsTests {
    private static func wide(_ text: String, _ size: Int, bigEndian: Bool) -> [UInt8] {
        text.utf8.flatMap { byte -> [UInt8] in
            let zeros = [UInt8](repeating: 0, count: size - 1)
            return bigEndian ? zeros + [byte] : [byte] + zeros
        }
    }

    static let xml: [[UInt8]] = [
        Array("<a/>".utf8), Array(" \r\n\t<?xml version='1.0'?>".utf8), Array("<!-- -->".utf8), Array("<_a".utf8),
        Array("<\u{44F}/>".utf8), [0xEF, 0xBB, 0xBF] + Array("<a".utf8), [UInt8](repeating: 0x20, count: 4096),
        [0xFF, 0xFE] + wide("<a", 2, bigEndian: false), [0xFE, 0xFF] + wide(" <a", 2, bigEndian: true),
        wide("<?xml", 2, bigEndian: false), wide("<?xml", 2, bigEndian: true),
        [0xFF, 0xFE] + wide(" ", 2, bigEndian: false) + [0x3C, 0, 0x4F, 0x04],
        [0xFF, 0xFE, 0, 0] + wide("<a", 4, bigEndian: false), [0, 0, 0xFE, 0xFF] + wide("<a", 4, bigEndian: true),
    ]

    static let other: [[UInt8]] = [
        [], Array("text <a>".utf8), Array("< 5".utf8), Array("<5".utf8), Array("   ".utf8),
        [0x89, 0x50, 0x4E, 0x47], [0xFF, 0xD8, 0xFF, 0xE0], Array("PK".utf8), Array("BM".utf8),
        [UInt8](repeating: 0, count: 4096), [0x3C, 0, 0, 0, 5, 0, 0, 0], [0xD0, 0xCF, 0x11, 0xE0],
    ]

    @Test(arguments: xml)
    func beginsAsXML(_ head: [UInt8]) {
        #expect(MentionParts.mayBeXML(head))
    }

    @Test(arguments: other)
    func isNoXML(_ head: [UInt8]) {
        #expect(!MentionParts.mayBeXML(head))
    }
}
