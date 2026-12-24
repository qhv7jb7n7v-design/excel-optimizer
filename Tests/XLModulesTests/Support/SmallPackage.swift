import Foundation
import Testing

@testable import XLModules

// Synthetic packages for cases no fixture has. The same builder as in XLCoreTests: test targets share no code.

/// A ZIP entry of a small package; every field defaults to the consistent value.
struct PackagePart {
    let name: String
    var data: [UInt8]
    var method = 0
    var declaredSize: Int?  // uncompressed
    var crc: UInt32?

    init(_ name: String, _ text: String) {
        self.init(name, bytes: Array(text.utf8))
    }

    init(_ name: String, bytes: [UInt8]) {
        self.name = name
        data = bytes
    }
}

/// A one-sheet `.xlsx` as ZIP entries, for the test to damage.
func smallWorkbook(workbook: String? = nil, sheet: String = "<a/>") -> [PackagePart] {
    let main = "http://schemas.openxmlformats.org/"
    func relationships(_ type: String, _ target: String) -> String {
        "<Relationships xmlns=\"\(main)package/2006/relationships\"><Relationship Id=\"r1\" "
            + "Type=\"\(main)officeDocument/2006/relationships/\(type)\" Target=\"\(target)\"/></Relationships>"
    }
    return [
        PackagePart(
            "[Content_Types].xml",
            "<Types xmlns=\"\(main)package/2006/content-types\">"
                + "<Default Extension=\"xml\" ContentType=\"application/xml\"/>"
                + "<Default Extension=\"rels\" "
                + "ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/>"
                + "<Override PartName=\"/xl/workbook.xml\" "
                + "ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml\"/>"
                + "</Types>"),
        PackagePart("_rels/.rels", relationships("officeDocument", "xl/workbook.xml")),
        PackagePart(
            "xl/workbook.xml",
            workbook ?? "<workbook xmlns=\"\(main)spreadsheetml/2006/main\" "
                + "xmlns:r=\"\(main)officeDocument/2006/relationships\">"
                + "<sheets><sheet name=\"S\" sheetId=\"1\" r:id=\"r1\"/></sheets></workbook>"),
        PackagePart("xl/_rels/workbook.xml.rels", relationships("worksheet", "worksheets/sheet1.xml")),
        PackagePart("xl/worksheets/sheet1.xml", sheet),
    ]
}

private let crcTable: [UInt32] = (0..<256).map { index in
    (0..<8).reduce(UInt32(index)) { value, _ in (value >> 1) ^ (value & 1 == 1 ? 0xEDB8_8320 : 0) }
}

func zip(_ parts: [PackagePart]) -> [UInt8] {
    func little(_ value: Int, _ width: Int) -> [UInt8] {
        (0..<width).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
    }
    func crc(_ bytes: [UInt8]) -> Int {
        var value = UInt32.max
        for byte in bytes { value = (value >> 8) ^ crcTable[Int((value ^ UInt32(byte)) & 0xFF)] }
        return Int(~value)
    }
    var out: [UInt8] = []
    var central: [UInt8] = []
    for part in parts {
        let name = Array(part.name.utf8)
        // version, flags, method, time and date, CRC, two sizes, name and extra lengths
        let fields =
            little(20, 2) + little(0, 2) + little(part.method, 2) + little(0, 4)
            + little(part.crc.map(Int.init) ?? crc(part.data), 4) + little(part.data.count, 4)
            + little(part.declaredSize ?? part.data.count, 4) + little(name.count, 2) + little(0, 2)
        central += little(0x0201_4b50, 4) + little(20, 2) + fields + little(0, 10) + little(out.count, 4) + name
        out += little(0x0403_4b50, 4) + fields + name + part.data
    }
    let offset = out.count
    out += central
    out += little(0x0605_4b50, 4) + little(0, 4) + little(parts.count, 2) + little(parts.count, 2)
    out += little(central.count, 4) + little(offset, 4) + little(0, 2)
    return out
}

func withFile<Result>(
    _ bytes: [UInt8], extension pathExtension: String, _ body: (URL) async throws -> Result
) async throws -> Result {
    let name = "xlopt-test-\(UUID().uuidString).\(pathExtension)"
    let url = FileManager.default.temporaryDirectory.appending(path: name)
    try Data(bytes).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    return try await body(url)
}

private struct SilentLog: CoreLog {
    func debug(_ message: @autoclosure () -> String) {}
    func warning(_ message: @autoclosure () -> String) {}
}

/// The workbook at `url` with other bytes in one part, named without the leading "/".
func rebuilt(_ url: URL, part changed: String, _ change: ([UInt8]) throws -> [UInt8]) async throws -> [UInt8] {
    let gate = await preflight(url, limits: ReadLimits(), log: SilentLog())
    let package = try #require(gate.package)
    let parts = try #require(gate.context).index.parts
    try #require(parts.contains { $0.rawValue == "/" + changed })
    return zip(
        try parts.map { part in
            let bytes = try package.stream(part).readAll(maxBytes: 1 << 20)
            let name = String(part.rawValue.dropFirst())
            return PackagePart(name, bytes: name == changed ? try change(bytes) : bytes)
        })
}

/// The beginning of what is no printer settings, whatever the type and the relationship say.
let disguises: [(name: String, start: [UInt8])] = [
    ("compound file", [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]), ("ZIP", [0x50, 0x4B, 3, 4]),
    ("empty ZIP", [0x50, 0x4B, 5, 6]), ("PNG", [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
    ("JPEG", [0xFF, 0xD8, 0xFF, 0xE0]), ("GIF", Array("GIF89a".utf8)), ("BMP", Array("BM".utf8)),
    ("TIFF", [0x49, 0x49, 0x2A, 0]), ("HD Photo", [0x49, 0x49, 0xBC, 1]), ("WMF", [0xD7, 0xCD, 0xC6, 0x9A]),
    ("EMF", [1, 0, 0, 0] + [UInt8](repeating: 0, count: 36) + Array(" EMF".utf8)), ("EMZ", [0x1F, 0x8B, 8, 0]),
]
