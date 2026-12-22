import Testing

@testable import XLCore
@testable import XLPackage

// RANGE-003 in the byte cutter (T3): a group with the areas of its element keeps the bytes of `sqref`, whatever the
// words of the plan. What L2 says to such a copy is in `L2FormatRangeTests`.

private func sheet(_ body: String) -> String {
    #"<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">"# + body + "</worksheet>"
}

private func rule(_ priority: Int) -> String {
    #"<cfRule type="expression" priority="\#(priority)"><formula>1</formula></cfRule>"#
}

private func block(_ areas: String, _ rules: Int...) -> String {
    "<conditionalFormatting sqref='\(areas)'>\(rules.map(rule).joined())</conditionalFormatting>"
}

private func cut(_ body: String, _ groups: [FormatGroup]) throws -> (text: String, tally: FormatTally) {
    let source = Array(sheet(body).utf8)
    let edit = SheetEdit(formats: [FormatBlockEdit(block: 0, rules: 2, groups: groups)])
    let found = try SheetCutter.locate(edit, in: MemoryByteSource(source), limits: ReadLimits())
    let patched = PatchedSource(MemoryByteSource(source), patches: found.patches)
    var result: [UInt8] = []
    var buffer = [UInt8](repeating: 0, count: 4096)
    while case let count = try buffer.withUnsafeMutableBytes({ try patched.read(into: $0) }), count > 0 {
        result += buffer[..<count]
    }
    return (String(decoding: result, as: UTF8.self), found.formats)
}

@Suite struct FormatRangeTextTests {
    @Test(arguments: [
        ("A:A", "A1:A1048576"), ("$A:$C", "A1:C1048576"), ("3:5", "A3:XFD5"), ("$3:$5", "A3:XFD5"),
        ("$A$1", "A1"), ("a1:b2", "A1:B2"), ("B2:A1", "A1:B2"), ("A1:A1", "A1"), ("A:XFD", "A1:XFD1048576"),
        ("A1  C:C", "A1 C1:C1048576"), ("A1&#32;C1:C1", "A1 C1"),
    ])
    func equalAreasKeepTheirBytes(written: String, planned: String) throws {
        // one group: only the rule goes
        let one = try cut(block(written, 1, 2), [FormatGroup(sqref: planned, rules: [0])])
        #expect(one.text == sheet(block(written, 1)))
        #expect(one.tally.sizeChange == -Int64(rule(2).utf8.count))
        // several: only the group with other areas gets new ones
        let two = try cut(
            block(written, 1, 2), [FormatGroup(sqref: planned, rules: [0]), FormatGroup(sqref: "A7", rules: [1])])
        #expect(two.text == sheet(block(written, 1) + block("A7", 2)))
    }

    @Test(arguments: [
        ("A:A", "A1:A1048575"), ("A:A", "A2:A1048576"), ("A:A", "B1:B1048576"), ("3:5", "A3:XFC5"),
        ("A1 C1", "C1 A1"), ("A1 A1", "A1"), ("A1:B1", "A1 B1"),
        // no reference: not guessed
        ("A", "A1:A1048576"), ("A:1", "A1"), ("A1:B", "A1:B1"), ("$A$", "A1"), ("A0", "A1"), ("A1:B2:C3", "A1:C3"),
        ("XFE:XFE", "A1"), ("A1048577", "A1"), ("", "A1"),
    ])
    func otherAreasAreWritten(written: String, planned: String) throws {
        let found = try cut(block(written, 1, 2), [FormatGroup(sqref: planned, rules: [0])])
        #expect(found.text == sheet(block(planned, 1)))
    }
}
