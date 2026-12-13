import Foundation
import Testing

@testable import XLCore

private let part = PartName(rawValue: "/xl/worksheets/sheet1.xml")
private let drawing = PartName(rawValue: "/xl/drawings/drawing1.xml")

private func encoded<Value: Encodable>(_ value: Value) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    encoder.userInfo[.redaction] = Redaction(profile: .interface, key: nil)
    return String(decoding: try encoder.encode(value), as: UTF8.self)
}

private func expectRoundTrip<Value: Codable & Equatable>(
    _ value: Value, _ json: String, sourceLocation: SourceLocation = #_sourceLocation
) throws {
    #expect(try encoded(value) == json, sourceLocation: sourceLocation)
    #expect(try JSONDecoder().decode(Value.self, from: Data(json.utf8)) == value, sourceLocation: sourceLocation)
}

private func expectUnknownKind<Value: Decodable>(_ type: Value.Type, sourceLocation: SourceLocation = #_sourceLocation)
{
    #expect(sourceLocation: sourceLocation) {
        try JSONDecoder().decode(Value.self, from: Data(#"{"kind":"nonsense"}"#.utf8))
    } throws: { error in
        guard case DecodingError.dataCorrupted(let context) = error else { return false }
        return context.codingPath.map(\.stringValue) == ["kind"] && context.debugDescription.contains("nonsense")
    }
}

/// The wire form of the enums with associated values (ADR-0008).
@Suite struct EnumJSONTests {
    @Test func textArgument() throws {
        try expectRoundTrip(TextArgument.integer(-5), #"{"kind":"integer","value":-5}"#)
        try expectRoundTrip(TextArgument.byteCount(1000), #"{"bytes":1000,"kind":"byteCount"}"#)
        try expectRoundTrip(TextArgument.part(part), #"{"kind":"part","part":"/xl/worksheets/sheet1.xml"}"#)
        try expectRoundTrip(
            TextArgument.sensitive(SensitiveText(value: "Plan", sensitivity: .userName)),
            #"{"kind":"sensitive","text":{"sensitivity":"userName","value":"Plan"}}"#)
        try expectRoundTrip(TextArgument.literal("ZIP64"), #"{"kind":"literal","token":"ZIP64"}"#)
    }

    @Test func sheetKey() throws {
        try expectRoundTrip(SheetKey.part(part), #"{"kind":"part","part":"/xl/worksheets/sheet1.xml"}"#)
        try expectRoundTrip(SheetKey.tabIndex(2), #"{"kind":"tabIndex","tabIndex":2}"#)
    }

    @Test func objectRef() throws {
        try expectRoundTrip(ObjectRef.part(part), #"{"kind":"part","part":"/xl/worksheets/sheet1.xml"}"#)
        try expectRoundTrip(
            ObjectRef.relationship(source: drawing, id: "rId2"),
            #"{"id":"rId2","kind":"relationship","source":"/xl/drawings/drawing1.xml"}"#)
        try expectRoundTrip(
            ObjectRef.sheet(.tabIndex(0)), #"{"kind":"sheet","sheet":{"kind":"tabIndex","tabIndex":0}}"#)
        try expectRoundTrip(
            ObjectRef.imageUsage(source: drawing, relationshipId: "rId1"),
            #"{"kind":"imageUsage","relationshipId":"rId1","source":"/xl/drawings/drawing1.xml"}"#)
    }

    @Test func partOwner() throws {
        try expectRoundTrip(PartOwner.workbook, #"{"kind":"workbook"}"#)
        try expectRoundTrip(PartOwner.sheet(part), #"{"kind":"sheet","sheet":"/xl/worksheets/sheet1.xml"}"#)
        try expectRoundTrip(PartOwner.sharedBetweenSheets, #"{"kind":"sharedBetweenSheets"}"#)
        try expectRoundTrip(PartOwner.unreachable, #"{"kind":"unreachable"}"#)
    }

    @Test func anUnknownKindIsRejected() {
        expectUnknownKind(TextArgument.self)
        expectUnknownKind(SheetKey.self)
        expectUnknownKind(ObjectRef.self)
        expectUnknownKind(PartOwner.self)
    }

    /// `"_0"` is what a synthesized `Codable` writes for an unlabelled associated value.
    /// Off while the goldens are being written: the tests run in parallel.
    @Test(.disabled(if: ProcessInfo.processInfo.environment["XLOPT_UPDATE_GOLDEN"] == "1"))
    func noGoldenHoldsASynthesizedForm() throws {
        let root = Fixtures.url("Report")
        let files = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
        var checked = 0
        for case let url as URL in files where url.pathExtension == "json" {
            let text = String(decoding: try Data(contentsOf: url), as: UTF8.self)
            #expect(!text.contains(#""_0""#), "\(url.lastPathComponent)")
            checked += 1
        }
        #expect(checked > 0)
    }
}
