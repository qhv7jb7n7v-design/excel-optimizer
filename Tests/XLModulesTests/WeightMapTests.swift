import Foundation
import Testing

@testable import XLModules

private func weigh(_ parts: [PackagePart]) async throws -> Analyzed<WeightMap> {
    try await withFile(zip(parts), extension: "xlsx") { try await analyze($0, with: WeightMapAnalyzer()) }
}

private func category(_ name: String, in report: WeightMap) -> WeightCategory? {
    report.parts.first { $0.name.rawValue == name }?.category
}

@Suite struct WeightMapTableTests {
    /// The table of version 4, spelled out once more: a change of it has to change the version and this test.
    @Test func versionFourOfTheTable() {
        #expect(CategoryTable.version == 4)
        let byRelationship: [String: WeightCategory] = [
            "worksheet": .sheets, "ms:xlMacrosheet": .sheets, "ms:namedSheetView": .sheets,
            "ms:xlBinaryIndex": .sheets, "customProperty": .sheets, "sharedStrings": .sharedStrings,
            "theme": .styles, "calcChain": .calcChain, "image": .media, "ms:hdphoto": .media,
            "vmlDrawing": .drawings, "themeOverride": .drawings, "ms:threadedComment": .comments,
            "queryTable": .tables, "ms:timeline": .pivot, "ms:Timeline": .pivot, "ms:TimelineCache": .pivot,
            "externalLink": .externalLinks, "ms:vbaProject": .vba, "ctrlProp": .embeddings,
            "customXmlProps": .customXml, "powerPivotData": .dataModel, "pkg:metadata/thumbnail": .metadata,
            "printerSettings": .printerSettings, "pkg:digital-signature/origin": .signatures,
            "officeDocument": .workbook, "xmlMaps": .workbook, "ms:rdArray": .workbook,
        ]
        for (type, expected) in byRelationship {
            #expect(CategoryTable.category(of: RelationshipKind(rawValue: type)) == expected, "\(type)")
        }
        let nested = "http://schemas.microsoft.com/office/2006/relationships/ui/userCustomization"
        #expect(CategoryTable.category(of: RelationshipKind(typeURI: nested)) == .workbook)
        #expect(CategoryTable.category(of: RelationshipKind(rawValue: "unknown:urn:x")) == nil)
        // compared with the case: only the two spellings of the specifications are known
        #expect(CategoryTable.category(of: RelationshipKind(rawValue: "ms:TIMELINE")) == nil)
    }

    @Test func contentTypesAreTheFallback() {
        let byContentType: [(String, WeightCategory)] = [
            ("application/vnd.openxmlformats-officedocument.spreadsheetml.sharedStrings+xml", .sharedStrings),
            ("application/vnd.openxmlformats-officedocument.spreadsheetml.customProperty", .sheets),
            ("IMAGE/PNG", .media),
            ("application/vnd.openxmlformats-officedocument.themeOverride+xml", .drawings),
            ("application/vnd.openxmlformats-package.relationships+xml", .packageStructure),
        ]
        for (type, expected) in byContentType {
            #expect(CategoryTable.category(ofContentType: type) == expected, "\(type)")
        }
        #expect(CategoryTable.category(ofContentType: "application/xml") == nil)
    }
}

@Suite struct WeightMapInvariantTests {
    private func sheets(_ footprint: Int64) -> CategoryWeight {
        CategoryWeight(
            category: .sheets, footprint: footprint, compressedSize: 0, uncompressedSize: 0, partCount: 1)
    }

    @Test(arguments: [99, 101])
    func aByteTooFewOrTooManyFailsTheModule(accounted: Int64) {
        #expect(throws: WeightMapImbalance(fileSize: 100, accounted: accounted)) {
            try WeightMapAnalyzer.checkBalance([sheets(accounted)], fileSize: 100)
        }
    }

    @Test func theWholeFileIsAccepted() throws {
        try WeightMapAnalyzer.checkBalance([sheets(60), sheets(40)], fileSize: 100)
    }
}

@Suite struct WeightMapPackageTests {
    @Test func aDirectoryEntryIsZipStructure() async throws {
        let report = try #require(try await weigh(smallWorkbook() + [PackagePart("xl/", "")]).output).report
        let overhead = try #require(report.categories.first { $0.category == .zipOverhead })
        // end record 22, plus the local header (30) and central record (46) of "xl/" with their names
        #expect(overhead.footprint == 22 + 30 + 3 + 46 + 3)
        #expect(overhead.partCount == 0)
        #expect(report.zipStructureBytes.archiveRecords == overhead.footprint)
        #expect(report.categories.reduce(0) { $0 + $1.footprint } == report.fileSize)
    }

    @Test func aSheetWithoutRelationshipIdHasNoWeight() async throws {
        let main = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
        let workbook =
            "<workbook xmlns=\"\(main)\"><sheets><sheet name=\"S\" sheetId=\"1\"/></sheets></workbook>"
        let report = try #require(try await weigh(smallWorkbook(workbook: workbook)).output).report
        #expect(report.sheets.isEmpty)
        #expect(category("/xl/worksheets/sheet1.xml", in: report) == .sheets)
    }

    @Test func aBrokenRootRelationshipNamesThePackageAsItsSource() async throws {
        var parts = smallWorkbook()
        let type = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/"
        parts[1] = PackagePart(
            "_rels/.rels",
            "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">"
                + "<Relationship Id=\"r1\" Type=\"\(type)officeDocument\" Target=\"xl/workbook.xml\"/>"
                + "<Relationship Id=\"r2\" Type=\"\(type)extended-properties\" Target=\"docProps/app.xml\"/>"
                + "</Relationships>")
        let output = try #require(try await weigh(parts).output)
        let finding = try #require(output.findings.first { $0.code.rawValue == "A-01.brokenRelationship" })
        #expect(finding.subjects == [.relationship(source: PartName(rawValue: "/"), id: "r2")])
        #expect(finding.severity == .warning)
    }

    @Test func declaredSizesDoNotOverflow() async throws {
        var parts = smallWorkbook()
        // two parts nothing reads, each declaring almost the whole range of the sum
        for name in ["a.bin", "b.bin"] {
            var part = PackagePart(name, "x")
            part.method = 8
            part.declaredSize = 0xFFFF_FFFE
            parts.append(part)
        }
        let report = try #require(try await weigh(parts).output).report
        let unknown = try #require(report.categories.first { $0.category == .unknown })
        #expect(unknown.uncompressedSize == 2 * 0xFFFF_FFFE)
        #expect(unknown.partCount == 2)
    }

    @Test func theSameFileGivesTheSameBytes() async throws {
        let url = Fixtures.url("A-01/pos_shared_image.xlsx")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let encode = {
            let report = try #require(try await analyze(url, with: WeightMapAnalyzer()).output).report
            return try encoder.encode(report.parts) + encoder.encode(report.categories)
                + encoder.encode(report.sharedBetweenSheets)
        }
        let first = try await encode()
        let second = try await encode()
        #expect(first == second)
    }
}
