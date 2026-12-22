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

    @Test func partAction() throws {
        try expectRoundTrip(PartAction.delete, #"{"kind":"delete"}"#)
        try expectRoundTrip(PartAction.recompressIfSmaller, #"{"kind":"recompressIfSmaller"}"#)
        try expectRoundTrip(
            PartAction.edit([XMLEdit(selector: .relationship(id: "rId3"), removal: .element, expectedMatches: 1)]),
            #"{"edits":[{"expectedMatches":1,"removal":{"kind":"element"},"selector":{"id":"rId3","kind":"relationship"}}],"kind":"edit"}"#
        )
    }

    @Test func elementSelector() throws {
        try expectRoundTrip(ElementSelector.relationship(id: "rId1"), #"{"id":"rId1","kind":"relationship"}"#)
        try expectRoundTrip(
            ElementSelector.contentTypeOverride(part: part),
            #"{"kind":"contentTypeOverride","part":"/xl/worksheets/sheet1.xml"}"#)
        try expectRoundTrip(
            ElementSelector.pageSetup(relationshipIds: ["rId1", "rId2"]),
            #"{"kind":"pageSetup","relationshipIds":["rId1","rId2"]}"#)
    }

    @Test func removal() throws {
        try expectRoundTrip(Removal.element, #"{"kind":"element"}"#)
        try expectRoundTrip(
            Removal.attribute(XMLName(.officeRelationships, "id")),
            #"{"kind":"attribute","localName":"id","namespace":"officeRelationships"}"#)
        try expectRoundTrip(Removal.attribute(XMLName(nil, "ref")), #"{"kind":"attribute","localName":"ref"}"#)
        for namespace in XMLNamespace.named {
            try expectRoundTrip(
                Removal.attribute(XMLName(namespace, "a")),
                #"{"kind":"attribute","localName":"a","namespace":"\#(namespace.token ?? "")"}"#)
        }
        #expect(throws: EncodingError.self) { try encoded(Removal.attribute(XMLName(.other(3), "a"))) }
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(
                Removal.self, from: Data(#"{"kind":"attribute","localName":"a","namespace":"nonsense"}"#.utf8))
        }
    }

    @Test func changeSetAndOpportunity() throws {
        let changeSet = ChangeSet([
            PartChange(
                part: part,
                action: .edit([
                    XMLEdit(
                        selector: .pageSetup(relationshipIds: ["rId1"]),
                        removal: .attribute(XMLName(.officeRelationships, "id")), expectedMatches: 1)
                ])),
            PartChange(part: drawing, action: .recompressIfSmaller),
        ])
        #expect(changeSet.changes.map(\.part) == [drawing, part])
        #expect(changeSet.scope == .full)
        let opportunity = OptimizationOpportunity(
            id: OpportunityID(rawValue: "META-001.printerSettings"), risk: .medium,
            confirmations: [.printerSettingsReset], changeSet: changeSet)
        let json = try encoded(opportunity)
        #expect(!json.contains(#""_0""#))
        #expect(json.contains(#""id":"META-001.printerSettings""#))
        #expect(json.contains(#""module":"META-001""#))
        #expect(json.contains(#""selectedByDefault":false"#))
        #expect(try JSONDecoder().decode(OptimizationOpportunity.self, from: Data(json.utf8)) == opportunity)
        // a declared scope that the changes do not give is refused
        let lying = try encoded(changeSet).replacingOccurrences(of: #""scope":"full""#, with: #""scope":"packageOnly""#)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(ChangeSet.self, from: Data(lying.utf8)) }
    }

    @Test func planErrorsAndConfirmations() throws {
        #expect(
            WriteConfirmation.allCases.map(\.rawValue) == [
                "signedPackage", "iterativeCalculation", "printerSettingsReset", "usedRangeChange",
                "futureInputFormat", "blankSheetFormats", "conditionalFormatMerge",
            ])
        try expectRoundTrip(
            PlanConflict(
                part: part, opportunities: [OpportunityID(rawValue: "B"), OpportunityID(rawValue: "A")],
                reason: .sameSelector),
            #"{"opportunities":["A","B"],"part":"/xl/worksheets/sheet1.xml","reason":"sameSelector"}"#)
    }

    @Test func sheetEditAction() throws {
        try expectRoundTrip(
            PartAction.editSheet(SheetEdit(formats: [FormatBlockEdit(block: 0, rules: 1, groups: [])])),
            #"{"kind":"editSheet","sheet":{"elements":[],"formats":[{"block":0,"groups":[],"rules":1}]}}"#)
        let full = PartAction.editSheet(
            SheetEdit(
                basis: SheetBasis(
                    boundary: DataBoundary(maxRow: 2, maxColumn: 3), styleClasses: [0, .max],
                    keep: [
                        KeepArea(
                            area: CellArea(firstRow: 4, firstColumn: 1, lastRow: 4, lastColumn: 2), reason: .merge)
                    ]),
                cells: CellTrim(expected: CellTrimCounts(cells: 7, rows: 2)),
                lines: LineStyleTrim(
                    input: [CellArea(firstRow: 5, firstColumn: 1, lastRow: 9, lastColumn: 1)],
                    expected: LineStyleCounts(
                        rows: 1, columns: 2, removedColumns: 3, removedRowsAlone: 4, removedRowsWithCells: 5)),
                formats: [FormatBlockEdit(block: 1, rules: 2, groups: [FormatGroup(sqref: "A1", rules: [0, 1])])]))
        #expect(try JSONDecoder().decode(PartAction.self, from: Data(encoded(full).utf8)) == full)
    }

    @Test func benefitAndConflictReasons() throws {
        #expect(ConflictReason.basisDiffers.rawValue == "basisDiffers")
        #expect(ConflictReason.sameSheetField.rawValue == "sameSheetField")
        let tidy = OptimizationOpportunity(
            id: OpportunityID(rawValue: "RANGE-002"), risk: .low,
            changeSet: ChangeSet([PartChange(part: part, action: .recompressIfSmaller)]), benefit: .tidy)
        let json = try encoded(tidy)
        #expect(json.contains(#""benefit":"tidy""#))
        #expect(try JSONDecoder().decode(OptimizationOpportunity.self, from: Data(json.utf8)) == tidy)
    }

    @Test func anUnknownKindIsRejected() {
        expectUnknownKind(TextArgument.self)
        expectUnknownKind(SheetKey.self)
        expectUnknownKind(ObjectRef.self)
        expectUnknownKind(PartOwner.self)
        expectUnknownKind(PartAction.self)
        expectUnknownKind(ElementSelector.self)
        expectUnknownKind(Removal.self)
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
