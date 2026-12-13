import Foundation
import Testing

@testable import XLPackage

/// A package with the given text parts, built in memory.
func withPackage<Result>(
    _ parts: [(String, String)], limits: ReadLimits = ReadLimits(), _ body: (ZipPackage) throws -> Result
) throws -> Result {
    let bytes = ZipBuilder(parts.map { ZipBuilder.Entry($0.0, Array($0.1.utf8), method: 8) }).build()
    return try withTemporaryFile(bytes) { url in
        let file = try ReadOnlyFile(url: url)
        let index = try ZipArchiveReader.read(file, limits: limits)
        return try body(
            ZipPackage(
                file: file, index: index, limits: limits,
                budget: DecompressionBudget(limit: limits.maxTotalUncompressedBytes)))
    }
}

let officeRelationshipPrefix = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/"

func relationshipsXML(_ items: [(id: String, type: String, target: String)], extra: String = "") -> String {
    "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">"
        + items.map {
            let type = $0.type.contains("://") ? $0.type : officeRelationshipPrefix + $0.type
            return "<Relationship Id=\"\($0.id)\" Type=\"\(type)\" Target=\"\($0.target)\"/>"
        }.joined() + extra + "</Relationships>"
}

func contentTypesXML(_ body: String) -> String {
    "<Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\">\(body)</Types>"
}

@Suite struct OPCTests {
    @Test(arguments: [
        ("/_rels/.rels", "rels"), ("/a.b/c", ""), ("/xl/media/image1.PNG", "png"), ("/x.tar.gz", "gz"), ("/a.", ""),
    ])
    func opcExtension(name: String, expected: String) {
        #expect(PartName(rawValue: name).opcExtension == expected)
    }

    @Test(arguments: [
        ("worksheets/sheet1.xml", "/xl/workbook.xml", "/xl/worksheets/sheet1.xml"),
        ("../media/a.png", "/xl/drawings/d.xml", "/xl/media/a.png"),
        ("./b.xml", "/xl/a.xml", "/xl/b.xml"),
        ("/docProps/app.xml", "/xl/a.xml", "/docProps/app.xml"),
        ("../../../../x", "/xl/a.xml", "/x"),
        ("a//b/", "/a.xml", "/a/b"),
        ("//server/x", "/a.xml", "//server/x"),
        ("", "/xl/a.xml", "/xl"),
    ])
    func resolve(target: String, source: String, expected: String) {
        #expect(PartName.resolve(target: target, from: PartName(rawValue: source)).rawValue == expected)
    }

    @Test func resolveFromTheRootAndRelationshipNames() {
        #expect(PartName.resolve(target: "xl/workbook.xml", from: nil).rawValue == "/xl/workbook.xml")
        let workbook = PartName(rawValue: "/xl/workbook.xml")
        #expect(workbook.relationshipsPart.rawValue == "/xl/_rels/workbook.xml.rels")
        #expect(PartName(rawValue: "/a.xml").relationshipsPart.rawValue == "/_rels/a.xml.rels")
        #expect(workbook.relationshipsPart.relationshipsSource == .part(workbook))
        #expect(PartName.rootRelationships.relationshipsSource == .packageRoot)
        #expect(workbook.relationshipsSource == nil)
        #expect(PartName(rawValue: "/xl/foo.rels").relationshipsSource == nil)
        #expect(PartName(rawValue: "/xl/_rels/.rels").relationshipsSource == nil)
        #expect(PartName(zipEntryName: "xl\\workbook.xml") == workbook)
    }

    /// The pairs of REL_PREFIXES and REL_ALIASES of the A-01 reference.
    @Test(arguments: [
        ("http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet", "worksheet"),
        ("http://purl.oclc.org/ooxml/officeDocument/relationships/worksheet", "worksheet"),
        (
            "http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties",
            "pkg:metadata/core-properties"
        ),
        (
            "http://schemas.openxmlformats.org/officedocument/2006/relationships/metadata/core-properties",
            "pkg:metadata/core-properties"
        ),
        ("http://schemas.microsoft.com/office/2006/relationships/vbaProject", "ms:vbaProject"),
        ("http://schemas.microsoft.com/office/2011/relationships/timeline/", "ms:timeline"),
        (
            "http://schemas.microsoft.com/office/2006/other/vbaProject",
            "unknown:http://schemas.microsoft.com/office/2006/other/vbaProject"
        ),
        (
            "http://schemas.openxmlformats.org/officedocument/2006/relationships/worksheet",
            "unknown:http://schemas.openxmlformats.org/officedocument/2006/relationships/worksheet"
        ),
        ("urn:x", "unknown:urn:x"),
        // near the nested Microsoft types, and none of them
        (
            "http://schemas.microsoft.com/office/2007/relationships/ui/extensibility/",
            "unknown:http://schemas.microsoft.com/office/2007/relationships/ui/extensibility/"
        ),
        (
            "http://schemas.microsoft.com/office/2007/relationships/UI/Extensibility",
            "unknown:http://schemas.microsoft.com/office/2007/relationships/UI/Extensibility"
        ),
        (
            "http://schemas.microsoft.com/office/2007/relationships/ui/x/extensibility",
            "unknown:http://schemas.microsoft.com/office/2007/relationships/ui/x/extensibility"
        ),
        ("http://schemas.microsoft.com/office/2007/relationships/ui%2Fextensibility", "ms:ui%2Fextensibility"),
        ("http://schemas.microsoft.com/office/2006/relationships/ui/userCustomization", "ms:userCustomization"),
        ("http://schemas.microsoft.com/office/2007/relationships/ui/extensibility", "ms:extensibility"),
        ("http://schemas.microsoft.com/office/2006/relationships/xlExternalLinkPath/xlStartup", "ms:xlStartup"),
        (
            "http://schemas.microsoft.com/office/2006/relationships/ui/vbaProject",
            "unknown:http://schemas.microsoft.com/office/2006/relationships/ui/vbaProject"
        ),
    ])
    func normalizedType(uri: String, expected: String) {
        #expect(RelationshipKind(typeURI: uri).rawValue == expected)
    }

    @Test func kindProperties() {
        #expect(RelationshipKind.xlMacrosheet.isSheet)
        #expect(!RelationshipKind.officeDocument.isSheet)
        #expect(!RelationshipKind(typeURI: "urn:x").isKnown)
        let posing = RelationshipKind(typeURI: officeRelationshipPrefix + "ms:vbaProject")
        #expect(!posing.isKnown)
    }

    @Test func contentTypesByOverrideThenDefault() throws {
        let xml = contentTypesXML(
            "<Default Extension=\"XML\" ContentType=\"application/xml\"/>"
                + "<Override PartName=\"/XL/Workbook.xml\" ContentType=\"main\"/>"
                + "<Override PartName=\"/gone.xml\" ContentType=\"x\"/>"
                + "<Default ContentType=\"ignored\"/>")
        try withPackage([("[Content_Types].xml", xml), ("xl/workbook.xml", "<a/>")]) { package in
            let types = try PackageGraphBuilder.readContentTypes(package, limits: ReadLimits())
            #expect(types.contentType(of: PartName(rawValue: "/xl/workbook.xml")) == "main")
            #expect(types.contentType(of: PartName(rawValue: "/other.xml")) == "application/xml")
            #expect(types.contentType(of: PartName(rawValue: "/other.bin")) == nil)
            #expect(types.overridesWithoutPart == ["/gone.xml"])
        }
    }

    @Test func conflictingContentTypesAreRefused() throws {
        let xml = contentTypesXML(
            "<Default Extension=\"xml\" ContentType=\"a\"/><Default Extension=\"XML\" ContentType=\"b\"/>")
        try withPackage([("[Content_Types].xml", xml)]) { package in
            #expect(throws: PartReadError.self) {
                _ = try PackageGraphBuilder.readContentTypes(package, limits: ReadLimits())
            }
        }
    }

    @Test func relationshipTargets() throws {
        let xml = relationshipsXML(
            [("r1", "worksheet", "Sheet.xml"), ("r2", "image", "#Sheet!A1"), ("r3", "image", "none.png")],
            extra: "<Relationship Id=\"r4\" Type=\"urn:x\" Target=\"http://a/?b&amp;c\" TargetMode=\"External\"/>")
        try withPackage([("xl/_rels/workbook.xml.rels", xml), ("xl/sheet.xml", "<a/>"), ("xl/workbook.xml", "<a/>")]) {
            package in
            let part = PartName(rawValue: "/xl/_rels/workbook.xml.rels")
            let items = try PackageGraphBuilder.readRelationships(package, part: part, limits: ReadLimits())
            #expect(items.map(\.id) == ["r1", "r2", "r3", "r4"])
            #expect(items.allSatisfy { $0.source == PartName(rawValue: "/xl/workbook.xml") })
            #expect(
                items.map(\.target) == [
                    .part(PartName(rawValue: "/xl/sheet.xml")), .fragment,
                    .missingPart(PartName(rawValue: "/xl/none.png")), .external("http://a/?b&c"),
                ])
            #expect(items[0].conformance == .transitional)
        }
    }

    @Test(arguments: [
        "<Relationship Id=\"r1\" Type=\"urn:x\"/>",
        "<Relationship Id=\"r1\" Type=\"urn:x\" Target=\"a\" TargetMode=\"external\"/>",
    ])
    func incompleteRelationshipRefusesThePart(element: String) throws {
        try withPackage([("_rels/.rels", relationshipsXML([], extra: element))]) { package in
            #expect(throws: PartReadError.self) {
                _ = try PackageGraphBuilder.readRelationships(package, part: .rootRelationships, limits: ReadLimits())
            }
        }
    }

    @Test func metadataIsReadWholeInACancelledTask() async throws {
        let many = (0..<2_000).map { (id: "r\($0)", type: "image", target: "a.png") }
        let xml = relationshipsXML(many)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            var limits = ReadLimits()
            limits.xmlChunkBytes = 1 << 10
            return try withPackage([("_rels/.rels", xml)]) { package in
                try PackageGraphBuilder.readRelationships(package, part: .rootRelationships, limits: limits).count
            }
        }
        let count = try await task.value
        #expect(count == 2_000)
    }
}
